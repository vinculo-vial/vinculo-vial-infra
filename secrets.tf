# Secretos en Secrets Manager. Tres tipos:
#   infra/<servicio>  los genera Terraform (contraseñas, URLs con credenciales, tokens).
#   app/<servicio>    claves criptográficas de la aplicación; se cargan con scripts/cargar-secretos.ps1.
#   files/<nombre>    credenciales que el servicio lee como archivo (Firebase, Google).

resource "random_password" "internal_service_token" {
  length  = 64
  special = false
}

resource "random_password" "admin_api_key" {
  for_each = toset(local.admin_services)
  length   = 64
  special  = false
}

locals {
  rabbitmq_url = var.hibernate ? "" : replace(
    aws_mq_broker.main[0].instances[0].endpoints[0],
    "amqps://",
    "amqps://${local.mq_user}:${random_password.mq.result}@",
  )

  database_url = {
    for s in local.db_services :
    s => "postgres://${s}:${random_password.db[s].result}@${aws_db_instance.main.address}:${aws_db_instance.main.port}/${s}?sslmode=require"
  }

  infra_secret_values = {
    identity = {
      POSTGRES_PASSWORD      = random_password.db["identity"].result
      RABBITMQ_URL           = local.rabbitmq_url
      INTERNAL_SERVICE_TOKEN = random_password.internal_service_token.result
      ADMIN_API_KEY          = random_password.admin_api_key["identity"].result
    }
    vehicle = {
      DATABASE_URL           = local.database_url["vehicle"]
      RABBITMQ_URL           = local.rabbitmq_url
      INTERNAL_SERVICE_TOKEN = random_password.internal_service_token.result
    }
    alert = {
      DATABASE_URL           = local.database_url["alert"]
      RABBITMQ_URL           = local.rabbitmq_url
      INTERNAL_SERVICE_TOKEN = random_password.internal_service_token.result
      ADMIN_API_KEY          = random_password.admin_api_key["alert"].result
    }
    notification = {
      DATABASE_URL  = local.database_url["notification"]
      RABBITMQ_URL  = local.rabbitmq_url
      SMTP_USERNAME = aws_iam_access_key.ses_smtp.id
      SMTP_PASSWORD = aws_iam_access_key.ses_smtp.ses_smtp_password_v4
    }
    audit = {
      DATABASE_URL = local.database_url["audit"]
      RABBITMQ_URL = local.rabbitmq_url
    }
    benefits = {
      DATABASE_URL  = local.database_url["benefits"]
      RABBITMQ_URL  = local.rabbitmq_url
      ADMIN_API_KEY = random_password.admin_api_key["benefits"].result
    }
    ia   = { RABBITMQ_URL = local.rabbitmq_url }
    core = { RABBITMQ_URL = local.rabbitmq_url }
  }

  infra_secret_services = [for s, ks in local.infra_secret_keys : s if length(ks) > 0]
  app_secret_services   = [for s, svc in local.services : s if length(svc.app_keys) > 0]
  file_secrets          = [for s, svc in local.services : svc.file.secret if svc.file != null]
}

resource "aws_secretsmanager_secret" "infra" {
  for_each                = toset(local.infra_secret_services)
  name                    = "${local.secret_prefix}/infra/${each.key}"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "infra" {
  for_each  = toset(local.infra_secret_services)
  secret_id = aws_secretsmanager_secret.infra[each.key].id
  secret_string = jsonencode({
    for k in local.infra_secret_keys[each.key] : k => local.infra_secret_values[each.key][k]
  })
}

# Contraseñas que usa la tarea db-init para crear los usuarios y las bases.
resource "aws_secretsmanager_secret" "db_init" {
  name                    = "${local.secret_prefix}/infra/db-init"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "db_init" {
  secret_id = aws_secretsmanager_secret.db_init.id
  secret_string = jsonencode(merge(
    { MASTER_PASSWORD = random_password.db_master.result },
    { for s in local.db_services : "PW_${s}" => random_password.db[s].result },
  ))
}

# Sin versión: el valor lo carga scripts/cargar-secretos.ps1 y nunca pasa por el state.
resource "aws_secretsmanager_secret" "app" {
  for_each                = toset(local.app_secret_services)
  name                    = "${local.secret_prefix}/app/${each.key}"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret" "file" {
  for_each                = toset(local.file_secrets)
  name                    = "${local.secret_prefix}/files/${each.key}"
  recovery_window_in_days = 0
}

# ── Email (SES por SMTP) ──────────────────────────────────────────────────────

resource "aws_sesv2_email_identity" "sender" {
  email_identity = var.ses_sender_email
}

resource "aws_iam_user" "ses_smtp" {
  name = "${local.name}-ses-smtp"
}

resource "aws_iam_user_policy" "ses_smtp" {
  name = "send-email"
  user = aws_iam_user.ses_smtp.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "ses:SendRawEmail"
      Resource  = "*"
      Condition = { StringEquals = { "ses:FromAddress" = var.ses_sender_email } }
    }]
  })
}

resource "aws_iam_access_key" "ses_smtp" {
  user = aws_iam_user.ses_smtp.name
}

# ── Imágenes: ECR como caché de Docker Hub ────────────────────────────────────

resource "aws_secretsmanager_secret" "dockerhub" {
  # ECR exige este prefijo en el nombre.
  name                    = "ecr-pullthroughcache/${local.name}-docker-hub"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "dockerhub" {
  secret_id = aws_secretsmanager_secret.dockerhub.id
  secret_string = jsonencode({
    username    = var.dockerhub_username
    accessToken = var.dockerhub_token
  })
}

resource "aws_ecr_pull_through_cache_rule" "dockerhub" {
  ecr_repository_prefix = "docker-hub"
  upstream_registry_url = "registry-1.docker.io"
  credential_arn        = aws_secretsmanager_secret.dockerhub.arn

  depends_on = [aws_secretsmanager_secret_version.dockerhub]
}
