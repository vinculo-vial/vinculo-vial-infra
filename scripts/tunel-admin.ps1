<#
.SYNOPSIS
  Abre un túnel desde tu PC al puerto de administración (8082) de Identity, Alert o Benefits.

.EXAMPLE
  .\scripts\tunel-admin.ps1 -Servicio alert
  # en otra consola:
  $key = (terraform output -json admin_api_keys | Out-String | ConvertFrom-Json).alert
  curl.exe -H "X-Admin-Api-Key: $key" http://127.0.0.1:8083/admin/...

.NOTES
  Necesita el Session Manager plugin de la AWS CLI. La tarea ops se detiene al cerrar el túnel.
#>
param(
    [Parameter(Mandatory)][ValidateSet('identity', 'alert', 'benefits')][string]$Servicio,
    [int]$PuertoLocal = 8083
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$o = terraform "-chdir=$root" output -json run_task | Out-String | ConvertFrom-Json
if ($LASTEXITCODE -ne 0) { throw 'terraform output falló.' }

$t = $o.tasks.ops
$destino = $o.admin_hosts.$Servicio
$net = "awsvpcConfiguration={subnets=[$($o.subnets -join ',')],securityGroups=[$($t.security_group)],assignPublicIp=DISABLED}"

$arn = aws ecs run-task --cluster $o.cluster --task-definition $t.family --launch-type FARGATE `
    --enable-execute-command --network-configuration $net --query 'tasks[0].taskArn' --output text
if ($LASTEXITCODE -ne 0 -or -not $arn -or $arn -eq 'None') { throw 'No se pudo lanzar la tarea ops.' }

try {
    Write-Host 'Esperando la tarea ops...'
    aws ecs wait tasks-running --cluster $o.cluster --tasks $arn

    $runtime = $null
    for ($i = 0; $i -lt 30; $i++) {
        $c = (aws ecs describe-tasks --cluster $o.cluster --tasks $arn --output json | Out-String | ConvertFrom-Json).tasks[0].containers[0]
        if ($c.managedAgents -and $c.managedAgents[0].lastStatus -eq 'RUNNING') { $runtime = $c.runtimeId; break }
        Start-Sleep -Seconds 5
    }
    if (-not $runtime) { throw 'El agente de ECS Exec no arrancó.' }

    $taskId = ($arn -split '/')[-1]
    Write-Host "Túnel: http://127.0.0.1:$PuertoLocal -> ${destino}:8082 (Ctrl+C para cerrar)"
    aws ssm start-session --target "ecs:$($o.cluster)_$($taskId)_$runtime" `
        --document-name AWS-StartPortForwardingSessionToRemoteHost `
        --parameters "host=$destino,portNumber=8082,localPortNumber=$PuertoLocal"
}
finally {
    aws ecs stop-task --cluster $o.cluster --task $arn --reason 'tunel cerrado' | Out-Null
    Write-Host 'Tarea ops detenida.'
}
