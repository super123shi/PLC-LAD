# =============================================================================
#  install.ps1 —— 把 dsh-plc-lad 挂进 DSH Desktop（**不往 App 目录复制任何东西**）
#
#  ⚠ 演进过程（都是实测踩的，别走回头路）：
#    ① 只往 profile 的 cordis.patch.yml 加一行           → 不加载（没人读它）
#    ② 只往 profile package.json 的 dsh.profile.bundles  → 不加载（没进 dependencies）
#    ③ 复制进 <App>\resources\app.asar.unpacked\...       → 能加载，但 **App 一升级就没了**
#       ↑ 用户明确否掉：升级后还得自己去 App 目录找文件，受不了
#    ④ 【本版】不复制，用 link: 直接指向你的项目目录 → 升级 App 不影响
#
#  依据：Desktop 按 profile package.json 的 dependencies（link:/file: 形式）建插件清单，
#        并写进 %DSH_HOME%\profiles\<profile>\desktop-plugins.lock.json。
#        link: 指向哪儿都行 —— 前提是插件自己能解析到 @deepseek-ai/dsh-tools，
#        这点已由 lib\index.js 的动态兜底解决（实测从任意目录都能加载）。
#
#  做三件事（都可逆）：
#    ① profile package.json：dependencies["dsh-plc-lad"] = "link:<本插件目录>"
#                            dsh.profile.bundles += "dsh-plc-lad"
#       （先备份 package.json.bak-dsh-plc-lad）
#    ② profile\node_modules\dsh-plc-lad 建目录联接 → 本插件目录
#    ③ 顺手清掉上一版复制进 App 目录的那一份（避免两份并存）
#
#  用法：
#    安装/修复（升级 DSH 后一般【不需要】跑）： powershell.exe -NoProfile -ExecutionPolicy Bypass -File install.ps1
#    卸载：                                      ... -File install.ps1 -Uninstall
#
#  ⚠ 装完需重启 DSH Desktop。验证（能搜到 = 已进插件清单）：
#      Select-String -Path "$env:DSH_HOME\profiles\desktop\desktop-plugins.lock.json" -Pattern plc-lad
# =============================================================================

[CmdletBinding()]
param(
    [switch]$Uninstall,
    [string]$ProfileName = 'desktop',
    [string]$PluginId = 'dsh-plc-lad'
)

$ErrorActionPreference = 'Stop'

$pluginDir = $PSScriptRoot                      # 插件的家：就留在项目里
$dshHome = $env:DSH_HOME
if (-not $dshHome) { Write-Output '环境变量 DSH_HOME 没设置。'; exit 1 }

$profileDir = Join-Path $dshHome ("profiles\" + $ProfileName)
$manifestPath = Join-Path $profileDir 'package.json'
$profileNM = Join-Path $profileDir 'node_modules'
$linkTarget = Join-Path $profileNM $PluginId
$legacyAppCopy = Join-Path $env:LOCALAPPDATA ('Programs\DeepSeek Harness Desktop\resources\app.asar.unpacked\node_modules\' + $PluginId)

if (-not (Test-Path -LiteralPath $manifestPath)) { Write-Output ('找不到 ' + $manifestPath); exit 1 }

function Read-Manifest { [IO.File]::ReadAllText($manifestPath, [Text.Encoding]::UTF8) | ConvertFrom-Json }
function Write-Manifest($obj) {
    [IO.File]::WriteAllText($manifestPath, (($obj | ConvertTo-Json -Depth 30) + "`r`n"), (New-Object Text.UTF8Encoding($false)))
}
function Remove-LinkTarget {
    if (-not (Test-Path -LiteralPath $linkTarget)) { return }
    $item = Get-Item -LiteralPath $linkTarget -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { [void](cmd /c rmdir "$linkTarget" 2>&1) }
    else { Remove-Item -LiteralPath $linkTarget -Recurse -Force }
}

if ($Uninstall) {
    $m = Read-Manifest
    Copy-Item $manifestPath ($manifestPath + '.bak-dsh-plc-lad') -Force
    if ($m.dependencies -and $m.dependencies.PSObject.Properties[$PluginId]) {
        $m.dependencies.PSObject.Properties.Remove($PluginId)
    }
    if ($m.dsh -and $m.dsh.profile -and $m.dsh.profile.bundles) {
        $m.dsh.profile.bundles = @($m.dsh.profile.bundles | Where-Object { $_ -ne $PluginId })
    }
    Write-Manifest $m
    Remove-LinkTarget
    if (Test-Path -LiteralPath $legacyAppCopy) { Remove-Item -LiteralPath $legacyAppCopy -Recurse -Force }
    Write-Output '已移除依赖 / bundles / 目录联接 / 旧 App 副本。重启 DSH Desktop 生效。'
    exit 0
}

$spec = 'link:' + ($pluginDir -replace '\\', '/')
Write-Output ('插件目录（不会被复制走）：' + $pluginDir)

# ---- ① profile manifest ----
$m = Read-Manifest
Copy-Item $manifestPath ($manifestPath + '.bak-dsh-plc-lad') -Force

if ($null -eq $m.dependencies) { $m | Add-Member -NotePropertyName dependencies -NotePropertyValue ([pscustomobject]@{}) -Force }
if ($m.dependencies.PSObject.Properties[$PluginId]) { $m.dependencies.$PluginId = $spec }
else { $m.dependencies | Add-Member -NotePropertyName $PluginId -NotePropertyValue $spec -Force }
Write-Output ('dependencies["' + $PluginId + '"] = ' + $spec)

if ($null -eq $m.dsh) { Write-Output '!! manifest 里没有 dsh 字段，不敢改。'; exit 1 }
if ($null -eq $m.dsh.profile) { $m.dsh | Add-Member -NotePropertyName profile -NotePropertyValue ([pscustomobject]@{}) -Force }
if ($null -eq $m.dsh.profile.bundles) { $m.dsh.profile | Add-Member -NotePropertyName bundles -NotePropertyValue @() -Force }

$bundles = @($m.dsh.profile.bundles)
if ($bundles -contains $PluginId) { Write-Output 'dsh.profile.bundles 里已有' }
else { $m.dsh.profile.bundles = @($bundles + $PluginId); Write-Output '已加入 dsh.profile.bundles' }
Write-Manifest $m

# ---- ② profile\node_modules 目录联接 ----
New-Item -ItemType Directory -Path $profileNM -Force | Out-Null
Remove-LinkTarget
$out = cmd /c mklink /J "$linkTarget" "$pluginDir" 2>&1
if ($LASTEXITCODE -eq 0) { Write-Output ('已建立目录联接：' + $linkTarget + '  →  ' + $pluginDir) }
else { Write-Output ('目录联接失败：' + ($out -join ' ')); exit 1 }

# ---- ③ 清掉上一版复制进 App 目录的副本 ----
if (Test-Path -LiteralPath $legacyAppCopy) {
    Remove-Item -LiteralPath $legacyAppCopy -Recurse -Force
    Write-Output '已删除上一版复制到 App 目录的副本（现在只有项目里这一份）'
}

Write-Output ''
Write-Output ('备份：' + $manifestPath + '.bak-dsh-plc-lad')
Write-Output '⚠ 重启 DSH Desktop，然后验证：'
Write-Output ('   Select-String -Path "' + (Join-Path $profileDir 'desktop-plugins.lock.json') + '" -Pattern plc-lad')
Write-Output ''
Write-Output '★ 以后升级 DSH Desktop 不用管它 —— 插件在你的项目目录里，升级不会动它。'
Write-Output '  万一 profile 被重建（例如修复安装），重跑一次本脚本即可恢复（幂等）。'
