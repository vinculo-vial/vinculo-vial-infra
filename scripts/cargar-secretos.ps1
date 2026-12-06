<#
.SYNOPSIS
  Carga en Secrets Manager las claves de aplicación de un servicio o un archivo de credenciales.

.EXAMPLE
  .\scripts\cargar-secretos.ps1 -Servicio vehicle -EnvFile D:\vv-prod\vehicle.env.prod
  .\scripts\cargar-secretos.ps1 -Archivo firebase-credentials -Ruta D:\vv-prod\firebase.json.prod

.NOTES
  Del .env solo toma las claves que el servicio necesita (terraform output app_secrets).
  El valor nunca pasa por el state de Terraform ni queda en el historial de la consola.
#>
[CmdletBinding(DefaultParameterSetName = 'Env')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Env')][string]$Servicio,
    [Parameter(Mandatory, ParameterSetName = 'Env')][string]$EnvFile,
    [Parameter(Mandatory, ParameterSetName = 'Archivo')][string]$Archivo,
    [Parameter(Mandatory, ParameterSetName = 'Archivo')][string]$Ruta
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$out = terraform "-chdir=$root" output -json | Out-String | ConvertFrom-Json
if ($LASTEXITCODE -ne 0) { throw 'terraform output falló: corré terraform init y apply primero.' }

$utf8 = New-Object System.Text.UTF8Encoding $false
$tmp = [System.IO.Path]::GetTempFileName()

try {
    if ($PSCmdlet.ParameterSetName -eq 'Env') {
        $info = $out.app_secrets.value.$Servicio
        if (-not $info) {
            $opciones = $out.app_secrets.value.PSObject.Properties.Name -join ', '
            throw "El servicio '$Servicio' no tiene claves de aplicación. Opciones: $opciones"
        }

        $vals = @{}
        foreach ($line in Get-Content -LiteralPath $EnvFile -Encoding UTF8) {
            if ($line -match '^\s*([A-Z0-9_]+)\s*=(.*)$') {
                $v = $Matches[2].Trim()
                if ($v.Length -ge 2) {
                    $first = $v[0]; $last = $v[$v.Length - 1]
                    if (($first -eq '"' -and $last -eq '"') -or ($first -eq "'" -and $last -eq "'")) {
                        $v = $v.Substring(1, $v.Length - 2)
                    }
                }
                $vals[$Matches[1]] = $v
            }
        }

        $secret = [ordered]@{}
        $faltan = @()
        foreach ($k in $info.keys) {
            if ([string]::IsNullOrEmpty($vals[$k])) { $faltan += $k } else { $secret[$k] = $vals[$k] }
        }
        if ($faltan.Count -gt 0) { throw "Faltan en ${EnvFile}: $($faltan -join ', ')" }

        [System.IO.File]::WriteAllText($tmp, ($secret | ConvertTo-Json -Compress), $utf8)
        $arn = $info.arn
    }
    else {
        $arn = $out.file_secrets.value.$Archivo
        if (-not $arn) {
            $opciones = $out.file_secrets.value.PSObject.Properties.Name -join ', '
            throw "No existe el secreto de archivo '$Archivo'. Opciones: $opciones"
        }
        $contenido = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $Ruta).Path)
        [System.IO.File]::WriteAllText($tmp, $contenido, $utf8)
    }

    aws secretsmanager put-secret-value --secret-id $arn --secret-string "file://$tmp" --query VersionId --output text | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'put-secret-value falló.' }
    Write-Host "Cargado: $arn"
}
finally {
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
}
