# run-wrapped.ps1 - bootstrap for dsh-plc-lad
# Invoked as: powershell.exe -NoProfile -ExecutionPolicy Bypass -File run-wrapped.ps1
#   $env:PLC_LAD_SCRIPT = absolute path to the target .ps1
#   $env:PLC_LAD_ARGS   = JSON **object** of named parameters, e.g. {"In":"D:\\x\\program.json"}
#
# WHY a wrapper file instead of "-Command":
#   passing a complex script through powershell.exe -Command makes PowerShell
#   re-parse the string and swallow the embedded double quotes
#   (observed: ("RAW=" + $raw) became (RAW= + $raw)).
#
# WHY a JSON object + hashtable splat instead of an argv array:
#   array splat passes elements **positionally** - "-In" becomes the VALUE of
#   position 0, so the real path has nowhere to bind and you get
#   "A positional parameter cannot be found that accepts argument '<path>'".
#   Hashtable splatting is the only form that binds named parameters.

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }
try { $OutputEncoding = [Text.Encoding]::UTF8 } catch { }

$target = $env:PLC_LAD_SCRIPT
if (-not $target) { Write-Output 'PLC_LAD_SCRIPT is not set'; exit 2 }
if (-not (Test-Path -LiteralPath $target)) { Write-Output ('script not found: ' + $target); exit 2 }

$params = @{}
$raw = $env:PLC_LAD_ARGS
if ($raw -and $raw.Trim() -ne '') {
    try {
        $obj = $raw | ConvertFrom-Json
        if ($null -ne $obj) {
            foreach ($p in $obj.PSObject.Properties) {
                if ($null -ne $p.Value -and "$($p.Value)" -ne '') { $params[$p.Name] = $p.Value }
            }
        }
    } catch {
        Write-Output ('bad PLC_LAD_ARGS: ' + $_.Exception.Message)
        exit 2
    }
}

$code = 0
try {
    & $target @params
    if ($null -ne $LASTEXITCODE) { $code = $LASTEXITCODE }
} catch {
    Write-Output $_.Exception.Message
    $code = 1
}
exit $code
