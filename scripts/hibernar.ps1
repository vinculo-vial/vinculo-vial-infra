<#
.SYNOPSIS
  Hiberna el entorno: destruye el broker y el NAT, deja los servicios en 0 y detiene RDS.

.EXAMPLE
  .\scripts\hibernar.ps1

.NOTES
  Terraform muestra el plan y pide confirmación. Se puede repetir: AWS enciende sola una RDS
  que lleva 7 días detenida, y otra corrida la vuelve a detener.
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$db = 'vinculo-vial-prod'

aws sts get-caller-identity | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Corré aws login' }

# El token queda solo en las variables de entorno de este proceso. No imprimirlo.
if (-not $env:TF_VAR_dockerhub_token) {
    $json = aws secretsmanager get-secret-value --secret-id "ecr-pullthroughcache/$db-docker-hub" `
        --query SecretString --output text | Out-String
    if ($LASTEXITCODE -ne 0) { throw 'No se pudo leer el secreto de Docker Hub.' }
    # El error de ConvertFrom-Json puede incluir el texto leído: se reemplaza.
    try { $env:TF_VAR_dockerhub_token = ($json | ConvertFrom-Json).accessToken }
    catch { throw 'El secreto de Docker Hub no es un JSON válido.' }
    if (-not $env:TF_VAR_dockerhub_token) { throw 'El secreto de Docker Hub no tiene accessToken.' }
}

terraform "-chdir=$root" apply "-var-file=envs/prod.tfvars" "-var=hibernate=true"
if ($LASTEXITCODE -ne 0) { throw 'terraform apply falló o se canceló. RDS no se detuvo.' }

$res = aws rds describe-db-instances --db-instance-identifier $db --output json | Out-String | ConvertFrom-Json
if ($LASTEXITCODE -ne 0) { throw "No se pudo consultar la RDS $db." }
$estado = $res.DBInstances[0].DBInstanceStatus

if ($estado -eq 'stopped' -or $estado -eq 'stopping') {
    Write-Host "La RDS $db ya está detenida o deteniéndose."
}
else {
    # Solo se puede detener una instancia disponible (puede estar arrancando o en un backup).
    if ($estado -ne 'available') {
        Write-Host "RDS en estado '$estado'. Esperando que quede disponible..."
        aws rds wait db-instance-available --db-instance-identifier $db
        if ($LASTEXITCODE -ne 0) { throw "La RDS $db no quedó disponible." }
    }
    aws rds stop-db-instance --db-instance-identifier $db | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "No se pudo detener la RDS $db." }
    Write-Host "Deteniendo la RDS $db."
}

Write-Host 'Entorno hibernado. Para volver: .\scripts\despertar.ps1'
