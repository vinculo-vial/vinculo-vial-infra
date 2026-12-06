<#
.SYNOPSIS
  Corre una tarea única en el cluster y espera a que termine.

.EXAMPLE
  .\scripts\ejecutar-tarea.ps1 -Tarea db-init   # usuarios y bases de cada servicio
  .\scripts\ejecutar-tarea.ps1 -Tarea core      # topología de RabbitMQ y buckets
#>
param(
    [Parameter(Mandatory)][ValidateSet('db-init', 'core')][string]$Tarea
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$o = terraform "-chdir=$root" output -json run_task | Out-String | ConvertFrom-Json
if ($LASTEXITCODE -ne 0) { throw 'terraform output falló.' }

$t = $o.tasks.$Tarea
$net = "awsvpcConfiguration={subnets=[$($o.subnets -join ',')],securityGroups=[$($t.security_group)],assignPublicIp=DISABLED}"

$arn = aws ecs run-task --cluster $o.cluster --task-definition $t.family --launch-type FARGATE `
    --network-configuration $net --query 'tasks[0].taskArn' --output text
if ($LASTEXITCODE -ne 0 -or -not $arn -or $arn -eq 'None') { throw "No se pudo lanzar $Tarea." }

Write-Host "Lanzada $arn. Esperando a que termine..."
aws ecs wait tasks-stopped --cluster $o.cluster --tasks $arn

$res = aws ecs describe-tasks --cluster $o.cluster --tasks $arn --output json | Out-String | ConvertFrom-Json
$c = $res.tasks[0].containers[0]
aws logs tail $t.log_group --since 30m

if ($c.exitCode -ne 0) {
    throw "$Tarea terminó mal. exitCode=$($c.exitCode) motivo=$($res.tasks[0].stoppedReason) $($c.reason)"
}
Write-Host "$Tarea terminó bien."
