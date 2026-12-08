<#
.SYNOPSIS
  Despierta un entorno hibernado: arranca RDS, crea el broker y el NAT y levanta los servicios.

.EXAMPLE
  .\scripts\despertar.ps1

.NOTES
  No pide confirmación. Crear el broker tarda varios minutos.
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

# ── RDS ───────────────────────────────────────────────────────────────────────

# Recién hibernado puede seguir deteniéndose, y en ese estado no se puede arrancar.
for ($i = 0; ; $i++) {
    $res = aws rds describe-db-instances --db-instance-identifier $db --output json | Out-String | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) { throw "No se pudo consultar la RDS $db." }
    $estado = $res.DBInstances[0].DBInstanceStatus
    if ($estado -ne 'stopping') { break }
    if ($i -ge 60) { throw "La RDS $db sigue deteniéndose." }
    Write-Host 'La RDS se está deteniendo. Esperando...'
    Start-Sleep -Seconds 30
}

if ($estado -eq 'stopped') {
    Write-Host "Arrancando la RDS $db..."
    aws rds start-db-instance --db-instance-identifier $db | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "No se pudo arrancar la RDS $db." }
}
if ($estado -ne 'available') {
    aws rds wait db-instance-available --db-instance-identifier $db
    if ($LASTEXITCODE -ne 0) { throw "La RDS $db no quedó disponible." }
}

# ── Broker, NAT, topología y servicios ────────────────────────────────────────

terraform "-chdir=$root" apply -auto-approve "-var-file=envs/prod.tfvars" "-var=hibernate=false" "-var=start_services=false"
if ($LASTEXITCODE -ne 0) { throw 'terraform apply (broker y NAT) falló.' }

# El broker es nuevo y está vacío. ejecutar-tarea.ps1 lanza una excepción si la tarea falla.
& (Join-Path $PSScriptRoot 'ejecutar-tarea.ps1') -Tarea core

terraform "-chdir=$root" apply -auto-approve "-var-file=envs/prod.tfvars" "-var=hibernate=false"
if ($LASTEXITCODE -ne 0) { throw 'terraform apply (servicios) falló.' }

# ── Verificación ──────────────────────────────────────────────────────────────

$cluster = terraform "-chdir=$root" output -raw cluster_name
if ($LASTEXITCODE -ne 0) { throw 'terraform output falló.' }

$lista = aws ecs list-services --cluster $cluster --output json | Out-String | ConvertFrom-Json
if ($LASTEXITCODE -ne 0) { throw 'No se pudieron listar los servicios.' }
$servicios = $lista.serviceArns

# El waiter corta a los 10 minutos: tres intentos son unos 30.
$estable = $false
for ($i = 1; $i -le 3 -and -not $estable; $i++) {
    Write-Host "Esperando que los servicios estén estables (intento $i de 3)..."
    aws ecs wait services-stable --cluster $cluster --services $servicios
    $estable = $LASTEXITCODE -eq 0
}

$res = aws ecs describe-services --cluster $cluster --services $servicios --output json | Out-String | ConvertFrom-Json
if ($LASTEXITCODE -ne 0) { throw 'No se pudo consultar los servicios.' }
$res.services | Sort-Object serviceName | Format-Table -AutoSize `
    @{ Name = 'servicio'; Expression = { $_.serviceName } },
    @{ Name = 'running'; Expression = { $_.runningCount } },
    @{ Name = 'desired'; Expression = { $_.desiredCount } } | Out-Host

$url = terraform "-chdir=$root" output -raw api_base_url
if ($LASTEXITCODE -ne 0) { throw 'terraform output falló.' }

# -k: con certificado, api_base_url usa el nombre del balanceador y el certificado es del dominio.
# El balanceador puede tardar un poco en dar por sana a la tarea nueva: se reintenta.
for ($i = 1; $i -le 6; $i++) {
    $respuesta = curl.exe -s -k -o NUL --max-time 15 -w '%{http_code} %{content_type}' "$url/"
    $curlExit = $LASTEXITCODE
    $codigo, $tipo = "$respuesta" -split ' ', 2
    $ok = $curlExit -eq 0 -and $codigo -eq '404' -and $tipo -like 'application/json*'
    if ($ok -or $i -eq 6) { break }
    Start-Sleep -Seconds 10
}

if ($ok) { Write-Host "OK: Kong responde en $url" }
else { Write-Warning "GET $url/ devolvió el código $codigo (curl: $curlExit)." }

if (-not $estable) { throw 'Los servicios no quedaron estables en 30 minutos (ver la tabla).' }
