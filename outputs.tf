output "api_base_url" {
  description = "URL base para la app. Con certificado, apuntá tu dominio (CNAME) a alb_dns_name y usá https://<dominio>."
  value       = var.certificate_arn == null ? "http://${aws_lb.main.dns_name}" : "https://${aws_lb.main.dns_name}"
}

output "alb_dns_name" {
  value = aws_lb.main.dns_name
}

output "evidence_bucket" {
  value = local.evidence_bucket
}

output "audit_bucket" {
  value = local.audit_bucket
}

output "cluster_name" {
  value = aws_ecs_cluster.main.name
}

# Lo leen los scripts de scripts/.
output "run_task" {
  value = {
    cluster = aws_ecs_cluster.main.name
    subnets = aws_subnet.private[*].id
    tasks = {
      core      = { family = aws_ecs_task_definition.core.family, security_group = aws_security_group.task["core"].id, log_group = aws_cloudwatch_log_group.task["core"].name }
      "db-init" = { family = aws_ecs_task_definition.db_init.family, security_group = aws_security_group.task["db-init"].id, log_group = aws_cloudwatch_log_group.task["db-init"].name }
      ops       = { family = aws_ecs_task_definition.ops.family, security_group = aws_security_group.task["ops"].id, log_group = aws_cloudwatch_log_group.task["ops"].name }
    }
    admin_hosts = { for s in local.admin_services : s => local.hosts[s] }
  }
}

output "app_secrets" {
  description = "Secreto y claves que espera cada servicio (scripts/cargar-secretos.ps1)."
  value = {
    for s in local.app_secret_services : s => {
      arn  = aws_secretsmanager_secret.app[s].arn
      keys = local.services[s].app_keys
    }
  }
}

output "file_secrets" {
  value = { for k, v in aws_secretsmanager_secret.file : k => v.arn }
}

output "admin_api_keys" {
  description = "Header X-Admin-Api-Key de cada puerto de administración."
  value       = { for s in local.admin_services : s => random_password.admin_api_key[s].result }
  sensitive   = true
}

output "log_groups" {
  value = { for k, v in aws_cloudwatch_log_group.task : k => v.name }
}
