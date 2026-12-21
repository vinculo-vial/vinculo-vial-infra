<#
.SYNOPSIS
  Borra todo lo de Vínculo Vial en AWS: lo que crea Terraform y lo que vive fuera de Terraform. Es irreversible.

.DESCRIPTION
  Sin parámetros es un simulacro: solo hace lecturas y muestra qué se borraría.
  Con -Confirmar ejecuta el borrado, en este orden:
    1. verifica la sesión de AWS;
    2. terraform destroy (con hibernate=true, que sirve con el stack hibernado o despierto);
    3. verifica que no quede nada de Terraform (si queda algo, corta antes de tocar el bucket del state);
    4. borra los repos de ECR docker-hub/*;
    5. vacía y borra los buckets vinculo-vial-* (menos el del state);
    6. borra el certificado de ACM;
    7. borra las identidades de SES (solo con -IncluirSES);
    8. vacía y borra el bucket del state.

.PARAMETER Confirmar
  Ejecuta el borrado. Sin este switch solo se muestra qué se borraría.

.PARAMETER IncluirSES
  Con -Confirmar, borra también las identidades de SES. Si no, solo las lista.

.EXAMPLE
  .\scripts\destruir-todo.ps1                          # simulacro: solo lecturas
  .\scripts\destruir-todo.ps1 -Confirmar               # borra todo menos las identidades de SES
  .\scripts\destruir-todo.ps1 -Confirmar -IncluirSES   # borra también las identidades de SES

.NOTES
  Se corre desde la raíz del repo. Los buckets con retención COMPLIANCE o legal hold no se pueden borrar:
  se informan y el script sigue con el próximo.
#>
param(
    [switch]$Confirmar,
    [switch]$IncluirSES
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$nombre = 'vinculo-vial-prod'
$tfvars = Join-Path $root 'envs/prod.tfvars'
$backend = Join-Path $root 'envs/prod.backend.hcl'
$utf8 = New-Object System.Text.UTF8Encoding($false)

$borrado = New-Object System.Collections.Generic.List[string]
$noBorrado = New-Object System.Collections.Generic.List[string]
$avisos = New-Object System.Collections.Generic.List[string]

# ── Funciones ─────────────────────────────────────────────────────────────────

# Lee un valor entre comillas de un archivo tfvars o hcl. Devuelve $null si no está.
function Get-ValorHcl {
    param([string]$Ruta, [string]$Clave)
    $patron = '^\s*' + [regex]::Escape($Clave) + '\s*=\s*"([^"]*)"'
    $m = Select-String -LiteralPath $Ruta -Pattern $patron | Select-Object -First 1
    if ($m) { return $m.Matches[0].Groups[1].Value }
    return $null
}

# Corre aws y devuelve el código de salida, stdout y stderr por separado. No lanza excepción.
function Invoke-Aws {
    param([string[]]$Argumentos, [string]$Region = $script:region)
    # En Windows PowerShell 5.1, con 2>&1 el stderr de un comando nativo se vuelve un error
    # terminante si $ErrorActionPreference es 'Stop'. Dentro de la función se baja a 'Continue'.
    $ErrorActionPreference = 'Continue'
    $todo = & aws @Argumentos --region $Region 2>&1
    $codigo = $LASTEXITCODE
    $salida = $todo | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | Out-String
    $err = ($todo | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { $_.ToString() }) -join "`n"
    [pscustomobject]@{ Codigo = $codigo; Salida = $salida; Error = $err.Trim() }
}

# Corre aws y devuelve el JSON ya convertido. Lanza una excepción si el comando falla.
function Get-AwsJson {
    param([string[]]$Argumentos, [string]$Mensaje)
    $r = Invoke-Aws $Argumentos
    if ($r.Codigo -ne 0) { throw "$Mensaje $($r.Error)".Trim() }
    if ([string]::IsNullOrWhiteSpace($r.Salida)) { return $null }
    $r.Salida | Out-String | ConvertFrom-Json
}

# Escribe un objeto como JSON en un archivo temporal UTF-8 sin BOM y devuelve la ruta.
function New-JsonTemporal {
    param($Objeto)
    $tmp = [System.IO.Path]::GetTempFileName()
    [System.IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $Objeto -Depth 5 -Compress), $utf8)
    return $tmp
}

# Una página de hasta 1000 entradas (versiones y delete markers) de un bucket.
function Get-PaginaVersiones {
    param([string]$Bucket, [string]$Token)
    $a = @('s3api', 'list-object-versions', '--bucket', $Bucket, '--max-items', '1000', '--output', 'json')
    if ($Token) { $a += @('--starting-token', $Token) }
    Get-AwsJson $a "No se pudieron listar las versiones de ${Bucket}."
}

# Cuenta versiones y delete markers de un bucket, sin tocar nada.
function Get-ConteoVersiones {
    param([string]$Bucket)
    $versiones = 0
    $marcadores = 0
    $token = $null
    do {
        $pagina = Get-PaginaVersiones $Bucket $token
        $token = $null
        if ($pagina) {
            $versiones += @($pagina.Versions | Where-Object { $_ }).Count
            $marcadores += @($pagina.DeleteMarkers | Where-Object { $_ }).Count
            $token = $pagina.NextToken
        }
    } while ($token)
    [pscustomobject]@{ Versiones = $versiones; Marcadores = $marcadores }
}

# Borra todas las versiones y delete markers de un bucket, de a 1000. Recorre con el token de la
# paginación, así los objetos que no se pueden borrar no hacen que el ciclo se repita para siempre.
function Clear-Bucket {
    param([string]$Bucket)
    $res = [pscustomobject]@{
        Borrados = 0
        Fallidos = 0
        Codigos  = (New-Object System.Collections.Generic.List[string])
    }
    $token = $null
    do {
        $pagina = Get-PaginaVersiones $Bucket $token
        $token = $null
        if (-not $pagina) { break }
        $token = $pagina.NextToken

        $lote = @()
        foreach ($v in @($pagina.Versions | Where-Object { $_ })) {
            $lote += [pscustomobject]@{ Key = $v.Key; VersionId = $v.VersionId }
        }
        foreach ($m in @($pagina.DeleteMarkers | Where-Object { $_ })) {
            $lote += [pscustomobject]@{ Key = $m.Key; VersionId = $m.VersionId }
        }
        if ($lote.Count -eq 0) { continue }

        $tmp = New-JsonTemporal @{ Objects = @($lote); Quiet = $true }
        try {
            $r = Invoke-Aws @('s3api', 'delete-objects', '--bucket', $Bucket, '--delete', "file://$tmp",
                '--bypass-governance-retention', '--output', 'json')
        }
        finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }

        if ($r.Codigo -ne 0) {
            # Falló la llamada entera: todo el lote queda sin borrar.
            $res.Fallidos += $lote.Count
            $res.Codigos.Add("falló delete-objects: $($r.Error)")
            continue
        }

        # Con Quiet solo vienen los errores, y delete-objects devuelve 0 aunque haya errores.
        $errores = @()
        if (-not [string]::IsNullOrWhiteSpace($r.Salida)) {
            $resp = $r.Salida | Out-String | ConvertFrom-Json
            $errores = @($resp.Errors | Where-Object { $_ })
        }
        foreach ($e in $errores) { $res.Codigos.Add([string]$e.Code) }
        $res.Fallidos += $errores.Count
        $res.Borrados += $lote.Count - $errores.Count
        Write-Host "    $($res.Borrados) borrados..."
    } while ($token)
    return $res
}

# Resume los códigos de error: "AccessDenied x3, ..."
function Format-Codigos {
    param($Codigos)
    (@($Codigos | Group-Object | ForEach-Object { "$($_.Name) x$($_.Count)" })) -join ', '
}

# Busca restos de Terraform. El bloque devuelve una línea por cada resto; si no puede consultar,
# también cuenta como resto: no se puede afirmar que esté limpio.
function Test-Resto {
    param([string]$Que, [scriptblock]$Buscar)
    try {
        foreach ($x in @(& $Buscar)) {
            if ($x) { $restos.Add("${Que}: $x") }
        }
    }
    catch { $restos.Add("${Que}: no se pudo verificar ($($_.Exception.Message))") }
}

# ── Configuración ─────────────────────────────────────────────────────────────

foreach ($ruta in @($tfvars, $backend)) {
    if (-not (Test-Path -LiteralPath $ruta)) { throw "Falta $ruta. Corré el script desde la raíz del repo." }
}

$bucketState = Get-ValorHcl $backend 'bucket'
if (-not $bucketState) { throw 'No se encontró bucket en envs/prod.backend.hcl.' }
$certificado = Get-ValorHcl $tfvars 'certificate_arn'
$remitente = Get-ValorHcl $tfvars 'ses_sender_email'

$region = Get-ValorHcl $tfvars 'aws_region'
if (-not $region) { $region = Get-ValorHcl $backend 'region' }
if (-not $region) { $region = 'us-east-1' }

# El certificado vive en la región de su ARN.
$regionCert = $region
if ($certificado -match '^arn:aws:acm:([^:]+):(\d{12}):certificate/') { $regionCert = $Matches[1] }

# ── 1. Sesión ─────────────────────────────────────────────────────────────────

$sesion = Invoke-Aws @('sts', 'get-caller-identity', '--output', 'json')
if ($sesion.Codigo -ne 0) { throw 'Corré aws login' }
$cuenta = ($sesion.Salida | Out-String | ConvertFrom-Json).Account
Write-Host "Cuenta de AWS: $cuenta (región $region)"

# Protección contra borrar en otra cuenta: el certificado de prod.tfvars tiene el ID de la cuenta.
if ($certificado -match '^arn:aws:acm:[^:]*:(\d{12}):' -and $Matches[1] -ne $cuenta) {
    throw "La sesión es de la cuenta $cuenta, pero el certificado de envs/prod.tfvars es de la $($Matches[1]). No se toca nada."
}

if ($Confirmar) {
    Write-Host 'MODO CONFIRMAR: se borra todo. Es irreversible.' -ForegroundColor Red
}
else {
    Write-Host 'SIMULACRO: solo lecturas. No se borra nada.' -ForegroundColor Yellow
}

$tokenPropio = $false
try {
    # ── 2. Token de Docker Hub ────────────────────────────────────────────────

    # El token queda solo en las variables de entorno de este proceso. No imprimirlo.
    # Terraform exige la variable aunque el destroy no la use: si el secreto ya no existe, va un relleno.
    if (-not $env:TF_VAR_dockerhub_token) {
        $tokenPropio = $true
        $r = Invoke-Aws @('secretsmanager', 'get-secret-value', '--secret-id', "ecr-pullthroughcache/$nombre-docker-hub",
            '--query', 'SecretString', '--output', 'text')
        $token = $null
        if ($r.Codigo -eq 0) {
            # El error de ConvertFrom-Json puede incluir el texto leído: se reemplaza.
            try { $token = ($r.Salida | Out-String | ConvertFrom-Json).accessToken } catch { $token = $null }
        }
        elseif ($r.Error -notmatch 'ResourceNotFoundException|marked for deletion|scheduled for deletion') {
            throw "No se pudo leer el secreto de Docker Hub. $($r.Error)"
        }
        $r = $null
        if (-not $token) { $token = 'relleno-no-se-usa-en-el-destroy' }
        $env:TF_VAR_dockerhub_token = $token
        $token = $null
    }

    # ── Simulacro ─────────────────────────────────────────────────────────────

    if (-not $Confirmar) {
        Write-Host ''
        Write-Host '== Terraform: plan -destroy ==' -ForegroundColor Cyan
        # -lock=false: el simulacro no escribe nada, ni siquiera el lock del state.
        terraform "-chdir=$root" plan -destroy -input=false -lock=false "-var-file=envs/prod.tfvars" "-var=hibernate=true"
        if ($LASTEXITCODE -ne 0) { $avisos.Add('terraform plan -destroy falló: no se sabe qué borraría Terraform (ver el error de arriba).') }

        Write-Host ''
        Write-Host '== Buckets vinculo-vial-* (versiones y delete markers) ==' -ForegroundColor Cyan
        try {
            $lista = Get-AwsJson @('s3api', 'list-buckets', '--output', 'json') 'No se pudieron listar los buckets.'
            $buckets = @($lista.Buckets | Where-Object { $_.Name -like 'vinculo-vial-*' } | ForEach-Object { $_.Name })
            if ($buckets.Count -eq 0) { Write-Host '  (ninguno)' }
            foreach ($b in $buckets) {
                try {
                    $c = Get-ConteoVersiones $b
                    $nota = if ($b -eq $bucketState) { '  <- bucket del state: se borra al final' } else { '' }
                    Write-Host "  $b : $($c.Versiones) versiones, $($c.Marcadores) delete markers$nota"
                }
                catch { $avisos.Add("No se pudo contar las versiones de ${b}: $($_.Exception.Message)") }
            }
            if ($buckets -notcontains $bucketState) {
                Write-Host "  (el bucket del state $bucketState no existe o no es visible)"
            }
        }
        catch { $avisos.Add($_.Exception.Message) }

        Write-Host ''
        Write-Host '== Repos de ECR docker-hub/* ==' -ForegroundColor Cyan
        try {
            $ecr = Get-AwsJson @('ecr', 'describe-repositories', '--output', 'json') 'No se pudieron listar los repos de ECR.'
            $repos = @($ecr.repositories | Where-Object { $_.repositoryName -like 'docker-hub/*' } | ForEach-Object { $_.repositoryName })
            if ($repos.Count -eq 0) { Write-Host '  (ninguno)' }
            foreach ($repo in $repos) { Write-Host "  $repo" }
        }
        catch { $avisos.Add($_.Exception.Message) }

        Write-Host ''
        Write-Host '== Certificado de ACM ==' -ForegroundColor Cyan
        if ($certificado) {
            $r = Invoke-Aws @('acm', 'describe-certificate', '--certificate-arn', $certificado, '--output', 'json') -Region $regionCert
            if ($r.Codigo -eq 0) {
                $cert = ($r.Salida | Out-String | ConvertFrom-Json).Certificate
                Write-Host "  $certificado ($($cert.DomainName), $($cert.Status))"
            }
            elseif ($r.Error -match 'ResourceNotFoundException') { Write-Host "  $certificado (ya no existe)" }
            else { $avisos.Add("No se pudo consultar el certificado: $($r.Error)") }
        }
        else { Write-Host '  (envs/prod.tfvars no define certificate_arn)' }

        Write-Host ''
        Write-Host '== Identidades de SES ==' -ForegroundColor Cyan
        try {
            $ses = Get-AwsJson @('sesv2', 'list-email-identities', '--output', 'json') 'No se pudieron listar las identidades de SES.'
            $identidades = @($ses.EmailIdentities | Where-Object { $_ })
            if ($identidades.Count -eq 0) { Write-Host '  (ninguna)' }
            foreach ($i in $identidades) {
                $nota = if ($remitente -and $i.IdentityName -eq $remitente) { '  <- la borra terraform destroy' } else { '' }
                Write-Host "  $($i.IdentityName) ($($i.IdentityType))$nota"
            }
            if ($identidades.Count -gt 0) { Write-Host '  Con -Confirmar solo se borran si se agrega -IncluirSES.' }
        }
        catch { $avisos.Add($_.Exception.Message) }

        Write-Host ''
        foreach ($a in $avisos) { Write-Warning $a }
        Write-Host 'Simulacro terminado: no se borró nada. Para borrar: .\scripts\destruir-todo.ps1 -Confirmar'
        if ($avisos.Count -gt 0) { exit 1 }
        return
    }

    # ── 3. terraform destroy ──────────────────────────────────────────────────

    # hibernate=true funciona con el stack hibernado y con el despierto. A veces la EIP falla con
    # InvalidNetworkInterfaceID.NotFound y se resuelve reintentando.
    Write-Host ''
    Write-Host '== Terraform: destroy ==' -ForegroundColor Cyan
    $destruido = $false
    for ($i = 1; $i -le 3 -and -not $destruido; $i++) {
        terraform "-chdir=$root" destroy -auto-approve -input=false "-var-file=envs/prod.tfvars" "-var=hibernate=true"
        if ($LASTEXITCODE -eq 0) { $destruido = $true }
        elseif ($i -lt 3) {
            Write-Warning "terraform destroy falló (intento $i de 3). Reintento en 60 s..."
            Start-Sleep -Seconds 60
        }
    }
    if (-not $destruido) { throw 'terraform destroy falló 3 veces. No se tocó nada más: revisá el error y volvé a correr el script.' }
    $borrado.Add('Recursos de Terraform (terraform destroy)')

    # ── 4. Verificación ───────────────────────────────────────────────────────

    Write-Host ''
    Write-Host '== Verificando que no quede nada de Terraform ==' -ForegroundColor Cyan
    $restos = New-Object System.Collections.Generic.List[string]

    Test-Resto 'Cluster de ECS' {
        $x = Get-AwsJson @('ecs', 'describe-clusters', '--clusters', $nombre, '--output', 'json') 'No se pudo consultar ECS.'
        @($x.clusters | Where-Object { $_.status -ne 'INACTIVE' }) | ForEach-Object { "$($_.clusterName) ($($_.status))" }
    }
    Test-Resto 'RDS' {
        $x = Get-AwsJson @('rds', 'describe-db-instances', '--output', 'json') 'No se pudo consultar RDS.'
        @($x.DBInstances | Where-Object { $_.DBInstanceIdentifier -eq $nombre }) | ForEach-Object { "$($_.DBInstanceIdentifier) ($($_.DBInstanceStatus))" }
    }
    Test-Resto 'Broker de MQ' {
        $x = Get-AwsJson @('mq', 'list-brokers', '--output', 'json') 'No se pudo consultar MQ.'
        @($x.BrokerSummaries | Where-Object { $_.BrokerName -like "$nombre*" }) | ForEach-Object { "$($_.BrokerName) ($($_.BrokerState))" }
    }
    Test-Resto 'Balanceador (ALB)' {
        $x = Get-AwsJson @('elbv2', 'describe-load-balancers', '--output', 'json') 'No se pudo consultar los balanceadores.'
        @($x.LoadBalancers | Where-Object { $_.LoadBalancerName -like "$nombre*" }) | ForEach-Object { "$($_.LoadBalancerName) ($($_.State.Code))" }
    }
    Test-Resto 'NAT gateway' {
        $x = Get-AwsJson @('ec2', 'describe-nat-gateways', '--filter', 'Name=state,Values=pending,available',
            'Name=tag:Project,Values=vinculo-vial', '--output', 'json') 'No se pudo consultar los NAT gateways.'
        @($x.NatGateways | Where-Object { $_ }) | ForEach-Object { "$($_.NatGatewayId) ($($_.State))" }
    }
    Test-Resto 'Secretos vinculo-vial/prod/' {
        $x = Get-AwsJson @('secretsmanager', 'list-secrets', '--filters', 'Key=name,Values=vinculo-vial/prod/', '--output', 'json') 'No se pudo consultar Secrets Manager.'
        @($x.SecretList | Where-Object { $_.Name -like 'vinculo-vial/prod/*' }) | ForEach-Object { $_.Name }
    }
    Test-Resto 'Log groups' {
        $x = Get-AwsJson @('logs', 'describe-log-groups', '--log-group-name-prefix', "/ecs/$nombre", '--output', 'json') 'No se pudo consultar CloudWatch Logs.'
        @($x.logGroups | Where-Object { $_ }) | ForEach-Object { $_.logGroupName }
    }

    if ($restos.Count -gt 0) {
        Write-Host 'Quedó algo de Terraform:' -ForegroundColor Red
        foreach ($x in $restos) { Write-Host "  - $x" -ForegroundColor Red }
        throw 'Terraform no dejó el entorno limpio. No se tocó nada más (ni ECR, ni buckets, ni el bucket del state). Resolvelo y volvé a correr el script.'
    }
    Write-Host '  Limpio.'

    # ── 5. Repos de ECR ───────────────────────────────────────────────────────

    Write-Host ''
    Write-Host '== ECR: repos docker-hub/* ==' -ForegroundColor Cyan
    try {
        $ecr = Get-AwsJson @('ecr', 'describe-repositories', '--output', 'json') 'No se pudieron listar los repos de ECR.'
        $repos = @($ecr.repositories | Where-Object { $_.repositoryName -like 'docker-hub/*' } | ForEach-Object { $_.repositoryName })
        if ($repos.Count -eq 0) { Write-Host '  (ninguno)' }
        foreach ($repo in $repos) {
            $r = Invoke-Aws @('ecr', 'delete-repository', '--repository-name', $repo, '--force', '--output', 'json')
            if ($r.Codigo -eq 0) { Write-Host "  Borrado $repo"; $borrado.Add("Repo de ECR $repo") }
            else { Write-Warning "No se pudo borrar $repo."; $noBorrado.Add("Repo de ECR ${repo}: $($r.Error)") }
        }
    }
    catch { $noBorrado.Add("Repos de ECR: $($_.Exception.Message)") }

    # ── 6. Buckets (menos el del state) ───────────────────────────────────────

    Write-Host ''
    Write-Host '== S3: buckets vinculo-vial-* ==' -ForegroundColor Cyan
    try {
        $lista = Get-AwsJson @('s3api', 'list-buckets', '--output', 'json') 'No se pudieron listar los buckets.'
        $buckets = @($lista.Buckets | Where-Object { $_.Name -like 'vinculo-vial-*' -and $_.Name -ne $bucketState } | ForEach-Object { $_.Name })
    }
    catch { $buckets = @(); $noBorrado.Add("Buckets de S3: $($_.Exception.Message)") }
    if ($buckets.Count -eq 0) { Write-Host '  (ninguno)' }

    foreach ($b in $buckets) {
        Write-Host "  Vaciando $b..."
        try {
            $res = Clear-Bucket $b
            if ($res.Fallidos -gt 0) {
                $cod = Format-Codigos $res.Codigos
                Write-Warning "${b}: quedan $($res.Fallidos) objetos que no se pueden borrar ($cod)."
                $noBorrado.Add("Bucket ${b}: quedan $($res.Fallidos) objetos sin borrar ($cod). Retención COMPLIANCE o legal hold: hay que esperar a que venza o sacar el legal hold. El bucket sigue existiendo.")
                continue
            }
            $r = Invoke-Aws @('s3api', 'delete-bucket', '--bucket', $b)
            if ($r.Codigo -eq 0) { Write-Host "  Borrado $b ($($res.Borrados) versiones y delete markers)"; $borrado.Add("Bucket $b") }
            else { Write-Warning "No se pudo borrar el bucket $b."; $noBorrado.Add("Bucket ${b}: vacío pero delete-bucket falló: $($r.Error)") }
        }
        catch { Write-Warning "${b}: $($_.Exception.Message)"; $noBorrado.Add("Bucket ${b}: $($_.Exception.Message)") }
    }

    # ── 7. Certificado de ACM ─────────────────────────────────────────────────

    Write-Host ''
    Write-Host '== ACM: certificado ==' -ForegroundColor Cyan
    if (-not $certificado) { Write-Host '  (envs/prod.tfvars no define certificate_arn)' }
    else {
        # El ALB tarda en soltar el certificado: se reintenta unos 5 minutos (30 x 10 s).
        $listo = $false
        for ($i = 1; $i -le 30 -and -not $listo; $i++) {
            $r = Invoke-Aws @('acm', 'delete-certificate', '--certificate-arn', $certificado) -Region $regionCert
            if ($r.Codigo -eq 0) { $listo = $true; Write-Host "  Borrado $certificado"; $borrado.Add("Certificado de ACM $certificado") }
            elseif ($r.Error -match 'ResourceNotFoundException') { $listo = $true; Write-Host '  El certificado ya no existe.' }
            elseif ($r.Error -match 'ResourceInUseException' -and $i -lt 30) {
                Write-Host "  El certificado sigue en uso (intento $i de 30). Espero 10 s..."
                Start-Sleep -Seconds 10
            }
            else { break }
        }
        if (-not $listo) { $noBorrado.Add("Certificado de ACM ${certificado}: $($r.Error)") }
    }

    # ── 8. Identidades de SES ─────────────────────────────────────────────────

    Write-Host ''
    Write-Host '== SES: identidades ==' -ForegroundColor Cyan
    try {
        $ses = Get-AwsJson @('sesv2', 'list-email-identities', '--output', 'json') 'No se pudieron listar las identidades de SES.'
        $identidades = @($ses.EmailIdentities | Where-Object { $_ } | ForEach-Object { $_.IdentityName })
        if ($identidades.Count -eq 0) { Write-Host '  (ninguna)' }
        foreach ($id in $identidades) {
            if (-not $IncluirSES) { Write-Host "  $id (no se borra: falta -IncluirSES)"; continue }
            $r = Invoke-Aws @('sesv2', 'delete-email-identity', '--email-identity', $id)
            if ($r.Codigo -eq 0) { Write-Host "  Borrada $id"; $borrado.Add("Identidad de SES $id") }
            else { Write-Warning "No se pudo borrar la identidad $id."; $noBorrado.Add("Identidad de SES ${id}: $($r.Error)") }
        }
        if (-not $IncluirSES -and $identidades.Count -gt 0) {
            $noBorrado.Add("Identidades de SES (sin -IncluirSES): $($identidades -join ', ')")
        }
    }
    catch { $noBorrado.Add("Identidades de SES: $($_.Exception.Message)") }

    # ── 9. Bucket del state ───────────────────────────────────────────────────

    # Solo si la verificación del paso 4 dio limpio (si no, el script ya cortó antes).
    Write-Host ''
    Write-Host '== S3: bucket del state ==' -ForegroundColor Cyan
    if ($restos.Count -eq 0) {
        try {
            $r = Invoke-Aws @('s3api', 'head-bucket', '--bucket', $bucketState)
            if ($r.Codigo -ne 0 -and $r.Error -match '404|Not Found|NoSuchBucket') { Write-Host "  $bucketState ya no existe." }
            elseif ($r.Codigo -ne 0) { throw $r.Error }
            else {
                Write-Host "  Vaciando $bucketState..."
                $res = Clear-Bucket $bucketState
                if ($res.Fallidos -gt 0) {
                    $cod = Format-Codigos $res.Codigos
                    Write-Warning "${bucketState}: quedan $($res.Fallidos) objetos sin borrar ($cod)."
                    $noBorrado.Add("Bucket del state ${bucketState}: quedan $($res.Fallidos) objetos sin borrar ($cod).")
                }
                else {
                    $r = Invoke-Aws @('s3api', 'delete-bucket', '--bucket', $bucketState)
                    if ($r.Codigo -eq 0) { Write-Host "  Borrado $bucketState"; $borrado.Add("Bucket del state $bucketState") }
                    else { $noBorrado.Add("Bucket del state ${bucketState}: delete-bucket falló: $($r.Error)") }
                }
            }
        }
        catch { Write-Warning "${bucketState}: $($_.Exception.Message)"; $noBorrado.Add("Bucket del state ${bucketState}: $($_.Exception.Message)") }
    }

    # ── 10. Resumen ───────────────────────────────────────────────────────────

    Write-Host ''
    Write-Host '== Resumen ==' -ForegroundColor Cyan
    Write-Host 'Borrado:' -ForegroundColor Green
    if ($borrado.Count -eq 0) { Write-Host '  (nada)' }
    foreach ($x in $borrado) { Write-Host "  - $x" }

    Write-Host 'No se pudo borrar:' -ForegroundColor Yellow
    if ($noBorrado.Count -eq 0) { Write-Host '  (nada)' }
    foreach ($x in $noBorrado) { Write-Host "  - $x" }

    Write-Host ''
    Write-Host 'Pendientes manuales:'
    Write-Host '  - Namecheap: borrar el CNAME "api" y el CNAME de validación de ACM (el nombre empieza con "_").'
    Write-Host '  - IAM: desactivar y borrar las access keys del usuario de IA (están filtradas) y, al final de todo, las de vv-admin.'
    Write-Host '  - Opcional: Docker Hub (token y repos), Play Console, o cerrar la cuenta de AWS.'
    Write-Host '  - Opcional: borrar bootstrap/terraform.tfstate, que quedó viejo (el bucket del state ya no existe).'

    if ($noBorrado.Count -gt 0) { exit 1 }
}
finally {
    # El token de relleno o el leído del secreto no deben quedar en la sesión de PowerShell.
    if ($tokenPropio) { Remove-Item Env:\TF_VAR_dockerhub_token -ErrorAction SilentlyContinue }
}
