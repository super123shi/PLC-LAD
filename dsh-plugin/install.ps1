# =============================================================================
#  install.ps1 —— 把 dsh-plc-lad 装进 DSH 的 desktop profile
#
#  ⚠ 上一版走错了路（2026-10-21 修正）：
#    当时以为"往 profile 的 cordis.patch.yml 追加一行"就能装载 —— **不行**。
#    DSH Desktop 的装载依据是 profile **package.json** 里的：
#        dsh.profile.bundles                ← bundles 层按这个列表挂载
#        dependencies                       ← 包要能被解析到
#    证据：@linxin666/dsh-client-ui-plugin-manager 的源码注释 ——
#        "adds dsh.bundle to the profile manifest's dsh.profile.bundles …
#         The bundles layer then mounts the …"
#    本脚本现在就是照这个做。
#
#  做两件事（都可逆）：
#    ① 复制本插件到 %DSH_HOME%\profiles\<profile>\node_modules\dsh-plc-lad
#       —— 必须是【实体目录】：插件要沿上级 node_modules 解析到
#          @deepseek-ai/dsh-tools（它在 %DSH_HOME%\profiles\node_modules 下）。
#    ② 往 profile package.json 的 dsh.profile.bundles 追加 "dsh-plc-lad"（幂等，
#       先备份成 package.json.bak-dsh-plc-lad），并顺手清掉旧版留下的 patch 行。
#
#  用法：
#    安装/更新： powershell.exe -NoProfile -ExecutionPolicy Bypass -File install.ps1
#    卸载：     ... -File install.ps1 -Uninstall
#
#  ⚠ 装完必须【重启 DSH Desktop】—— 插件只在进程启动时装载。
# =============================================================================

[CmdletBinding()]
param(
    [switch]$Uninstall,
    [string]$ProfileName = 'desktop',
    [string]$PluginId = 'dsh-plc-lad'
)

$ErrorActionPreference = 'Stop'

$src = $PSScriptRoot
$dshHome = $env:DSH_HOME
if (-not $dshHome) { Write-Output '环境变量 DSH_HOME 没设置，无法定位 profile。'; exit 1 }

$profileDir = Join-Path $dshHome ("profiles\" + $ProfileName)
$target = Join-Path $profileDir ("node_modules\" + $PluginId)
$manifestPath = Join-Path $profileDir 'package.json'
$patchPath = Join-Path $profileDir 'cordis.patch.yml'

if (-not (Test-Path -LiteralPath $manifestPath)) {
    Write-Output ("找不到 profile manifest：" + $manifestPath)
    Write-Output 'profile 名不对？用 -ProfileName 指定。'
    exit 1
}

$BEGIN = '# --- dsh-plc-lad BEGIN (由 dsh-plugin\install.ps1 管理) ---'
$END = '# --- dsh-plc-lad END ---'

function Read-Manifest {
    [IO.File]::ReadAllText($manifestPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
}
function Write-Manifest($obj) {
    $json = $obj | ConvertTo-Json -Depth 30
    [IO.File]::WriteAllText($manifestPath, $json + "`r`n", (New-Object Text.UTF8Encoding($false)))
}
function Remove-LegacyPatchRow {
    if (-not (Test-Path -LiteralPath $patchPath)) { return }
    $text = [IO.File]::ReadAllText($patchPath, [Text.Encoding]::UTF8)
    if (-not $text.Contains($BEGIN)) { return }
    $kept = New-Object System.Collections.ArrayList
    $skip = $false
    foreach ($l in ($text -split "`r?`n")) {
        if ($l.Trim() -eq $BEGIN) { $skip = $true; continue }
        if ($l.Trim() -eq $END) { $skip = $false; continue }
        if (-not $skip) { [void]$kept.Add($l) }
    }
    [IO.File]::WriteAllText($patchPath, (($kept -join "`r`n") + "`r`n"), (New-Object Text.UTF8Encoding($false)))
    Write-Output '已清理旧版留在 cordis.patch.yml 里的 patch 行'
}

# ---------------------------------------------------------------------------
# 卸载
# ---------------------------------------------------------------------------
if ($Uninstall) {
    $m = Read-Manifest
    if (@($m.dsh.profile.bundles) -contains $PluginId) {
        Copy-Item $manifestPath ($manifestPath + '.bak-dsh-plc-lad') -Force
        $m.dsh.profile.bundles = @($m.dsh.profile.bundles | Where-Object { $_ -ne $PluginId })
        Write-Manifest $m
        Write-Output ('已从 dsh.profile.bundles 移除：' + $PluginId)
    }
    if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Recurse -Force; Write-Output ('已删除：' + $target) }
    Remove-LegacyPatchRow
    Write-Output '卸载完成。重启 DSH Desktop 生效。'
    exit 0
}

# ---------------------------------------------------------------------------
# ① 复制插件（实体目录）
# ---------------------------------------------------------------------------
if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Recurse -Force }
New-Item -ItemType Directory -Path $target -Force | Out-Null
foreach ($item in @('package.json', 'cordis.patch.yml', 'README.md')) {
    $s = Join-Path $src $item
    if (Test-Path -LiteralPath $s) { Copy-Item -LiteralPath $s -Destination $target -Force }
}
Copy-Item -LiteralPath (Join-Path $src 'lib') -Destination $target -Recurse -Force
Write-Output ('已安装到：' + $target)

# ---------------------------------------------------------------------------
# ② 登记进 dsh.profile.bundles
# ---------------------------------------------------------------------------
$m = Read-Manifest
Copy-Item $manifestPath ($manifestPath + '.bak-dsh-plc-lad') -Force

if ($null -eq $m.dsh) { Write-Output '!! profile manifest 里没有 dsh 字段，不敢改。'; exit 1 }
if ($null -eq $m.dsh.profile) {
    $m.dsh | Add-Member -NotePropertyName profile -NotePropertyValue ([pscustomobject]@{}) -Force
}
if ($null -eq $m.dsh.profile.bundles) {
    $m.dsh.profile | Add-Member -NotePropertyName bundles -NotePropertyValue @() -Force
}

$bundles = @($m.dsh.profile.bundles)
if ($bundles -contains $PluginId) {
    Write-Output ('dsh.profile.bundles 里已有 ' + $PluginId + '，跳过。')
} else {
    $m.dsh.profile.bundles = @($bundles + $PluginId)
    Write-Manifest $m
    Write-Output ('已加入 dsh.profile.bundles：' + $PluginId)
}

# ---------------------------------------------------------------------------
# ③ 清掉旧版遗留的 patch 行（避免同一插件被注册两次）
# ---------------------------------------------------------------------------
Remove-LegacyPatchRow

Write-Output ''
Write-Output ('完成。备份在：' + $manifestPath + '.bak-dsh-plc-lad')
Write-Output '⚠ 重启 DSH Desktop 后，工具列表里应出现 plc_ask_requirements / plc_build / plc_lint / plc_render / plc_deploy / plc_selftest / plc_env。'
Write-Output '  如果重启后没有出现：把 package.json.bak-dsh-plc-lad 拷回 package.json 即可恢复原状。'
