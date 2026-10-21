# =============================================================================
#  tia_list.ps1 —— 列出所有 TIA 实例 + 各自开着的工程 + 工程里的块
#  （只读。动手改工程之前先跑它，防止改错项目。旧手册里就踩过"两个几乎同名的工程"。）
#
#  用法：
#    powershell.exe -NoProfile -ExecutionPolicy Bypass -File tia_list.ps1
#    可选： -Blocks   也把每个工程的块列出来（慢一点）
#           -To       也列出工艺对象
#
#  退出码：0 = 成功列出；1 = 连不上
# =============================================================================

[CmdletBinding()]
param([switch]$Blocks, [switch]$To)

$ErrorActionPreference = 'Continue'
$ToolDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $ToolDir 'tia_common.ps1')

Write-Output '=== tia_list.ps1 ==='
Assert-WindowsPowerShell

$dlls = Import-Openness -ProfilePath (Join-Path (Split-Path -Parent $ToolDir) '配置\profile.json')
Write-Output ('Openness: ' + $dlls.root)

$procs = @([Siemens.Engineering.TiaPortal]::GetProcesses())
Write-Output ('TIA_INSTANCES=' + $procs.Count)
if ($procs.Count -eq 0) {
    Write-Output '没有正在运行的 TIA Portal。'
    Write-Output '（博图明明开着却是 0？→ 你八成是用 pwsh 跑的；pwsh 不在白名单会静默返回空。）'
    exit 1
}

$i = 0
foreach ($p in $procs) {
    $i++
    Write-Output ('=== INSTANCE ' + $i + ' ===')
    try {
        $tia = $p.Attach()
    } catch {
        Write-Output ('  ATTACH_FAILED: ' + $_.Exception.Message)
        continue
    }
    try {
        foreach ($proj in @($tia.Projects)) {
            $path = ''
            try { $path = $proj.Path.FullName } catch { }
            Write-Output ('  PROJECT: ' + $proj.Name + '   PATH=' + $path)
            $plc = Get-PlcSoftwareFromProject $proj
            if (-not $plc) { Write-Output '    (没有 PLC)'; continue }
            Write-Output ('    PLC: ' + $plc.Name)

            if ($To) {
                $n = 0
                foreach ($to in $plc.TechnologicalObjectGroup.TechnologicalObjects) { $n++; Write-Output ('    TO: ' + $to.Name) }
                if ($n -eq 0) { Write-Output '    TO: (无 —— 要跑 MC_* 必须先在博图里建工艺对象)' }
            }

            if ($Blocks) {
                $st = New-Object System.Collections.Stack
                $st.Push($plc.BlockGroup)
                while ($st.Count -gt 0) {
                    $g = $st.Pop()
                    foreach ($b in $g.Blocks) {
                        $num = ''
                        try { $num = $b.Number } catch { }
                        Write-Output ('    BLOCK  ' + $b.Name + '   #' + $num)
                    }
                    foreach ($s in $g.Groups) { $st.Push($s) }
                }
            }
        }
    } catch {
        Write-Output ('  (枚举工程失败: ' + $_.Exception.Message + ')')
    }
    try { $tia.Dispose() } catch { }
}
Write-Output 'DONE'
exit 0
