locals {
  name          = "vinculo-vial-${var.environment}"
  namespace     = "${var.environment}.vinculo-vial.internal"
  secret_prefix = "vinculo-vial/${var.environment}"
  azs           = slice(data.aws_availability_zones.available.names, 0, 2)
  account_id    = data.aws_caller_identity.current.account_id
  ecr_registry  = "${local.account_id}.dkr.ecr.${var.aws_region}.amazonaws.com"

  # Los buckets los crea y configura Core (Object Lock solo se habilita al crear
  # el bucket). Terraform fija el nombre y da los permisos. El sufijo sale de la
  # cuenta, así que es el mismo después de un destroy: Core reusa los buckets.
  bucket_suffix   = substr(sha256(local.account_id), 0, 8)
  evidence_bucket = "vinculo-vial-evidence-${var.environment}-${local.bucket_suffix}"
  audit_bucket    = "vinculo-vial-audit-${var.environment}-${local.bucket_suffix}"

  db_services    = ["notification", "vehicle", "alert", "identity", "audit", "benefits"]
  mq_services    = ["core", "notification", "vehicle", "alert", "identity", "audit", "benefits", "ia"]
  kong_upstreams = ["identity", "vehicle", "alert", "notification", "benefits"]
  admin_services = ["identity", "alert", "benefits"]

  hosts = { for s in local.kong_upstreams : s => "${s}.${local.namespace}" }

  # Servicios permanentes. Core no está: es una tarea que se corre una vez por despliegue.
  #   ports:     puertos del contenedor (los SG deciden quién llega a cada uno).
  #   app_keys:  claves de aplicación que se cargan a mano en Secrets Manager.
  #   file:      secreto que el servicio lee como archivo.
  services = {
    gateway = {
      ports        = [8000, 8100]
      stop_timeout = 30
      app_keys     = ["APP_ATTESTATION_PSK"]
      file = var.attestation_source == "google" ? {
        secret   = "google-service-account"
        mount    = "/etc/vinculo-vial"
        filename = "google-service-account.json"
      } : null
    }
    identity = {
      ports        = [8080, 8081, 8082]
      stop_timeout = 20
      app_keys     = ["IDENTITY_HPKE_PRIVATE_KEY", "AES_KEY", "HMAC_SECRET", "EMAIL_CODE_HMAC_KEY", "JWT_PRIVATE_KEY"]
      file         = null
    }
    vehicle = {
      ports        = [8080, 8081]
      stop_timeout = 20
      app_keys     = ["VEHICLE_HPKE_PRIVATE_KEY", "PAT_AES_KEY", "PAT_HMAC_SECRET", "ALERT_DEDUP_HMAC_KEY"]
      file         = null
    }
    alert = {
      ports        = [8080, 8082]
      stop_timeout = 10
      app_keys     = []
      file         = null
    }
    notification = {
      ports        = [8080]
      stop_timeout = 30
      app_keys     = []
      file = {
        secret   = "firebase-credentials"
        mount    = "/app"
        filename = "firebase-credentials.json"
      }
    }
    audit = {
      ports        = [8080]
      stop_timeout = 40
      app_keys     = []
      file         = null
    }
    benefits = {
      ports        = [8080, 8082]
      stop_timeout = 20
      app_keys     = ["BENEFITS_CODE_AES_KEY", "BENEFITS_CODE_HMAC_KEY"]
      file         = null
    }
    ia = {
      ports        = [8080]
      stop_timeout = 30
      app_keys     = ["IA_HPKE_PRIVATE_KEY"]
      file         = null
    }
  }

  # Claves que Terraform genera o conoce, por servicio. Los valores están en secrets.tf.
  infra_secret_keys = {
    gateway      = []
    identity     = ["POSTGRES_PASSWORD", "RABBITMQ_URL", "INTERNAL_SERVICE_TOKEN", "ADMIN_API_KEY"]
    vehicle      = ["DATABASE_URL", "RABBITMQ_URL", "INTERNAL_SERVICE_TOKEN"]
    alert        = ["DATABASE_URL", "RABBITMQ_URL", "INTERNAL_SERVICE_TOKEN", "ADMIN_API_KEY"]
    notification = ["DATABASE_URL", "RABBITMQ_URL", "SMTP_USERNAME", "SMTP_PASSWORD"]
    audit        = ["DATABASE_URL", "RABBITMQ_URL"]
    benefits     = ["DATABASE_URL", "RABBITMQ_URL", "ADMIN_API_KEY"]
    ia           = ["RABBITMQ_URL"]
    core         = ["RABBITMQ_URL"]
  }

  default_task_sizes = {
    gateway      = { cpu = 512, memory = 1024 }
    identity     = { cpu = 512, memory = 1024 }
    vehicle      = { cpu = 256, memory = 512 }
    alert        = { cpu = 256, memory = 512 }
    notification = { cpu = 256, memory = 512 }
    audit        = { cpu = 256, memory = 512 }
    benefits     = { cpu = 256, memory = 512 }
    ia           = { cpu = 2048, memory = 4096 }
    core         = { cpu = 256, memory = 512 }
  }
  task_sizes = merge(local.default_task_sizes, var.task_sizes)

  images = {
    for s in concat(keys(local.services), ["core"]) :
    s => "${local.ecr_registry}/${aws_ecr_pull_through_cache_rule.dockerhub.ecr_repository_prefix}/${var.dockerhub_namespace}/vinculo-vial-${s}:${var.image_tags[s]}"
  }

  # ── Configuración no secreta (config/<servicio>.env) ────────────────────────
  template_vars = {
    aws_region         = var.aws_region
    evidence_bucket    = local.evidence_bucket
    audit_bucket       = local.audit_bucket
    smtp_from          = "${var.ses_sender_name} <${var.ses_sender_email}>"
    ia_hpke_public_key = var.ia_hpke_public_key
    audit_public_key   = var.audit_public_key
    audit_key_id       = var.audit_key_id
    db_host            = aws_db_instance.main.address
    db_port            = aws_db_instance.main.port
    vpc_cidr           = var.vpc_cidr
    attestation_source = var.attestation_source
    # Kong espera el PEM en una línea, con \n literales (igual que en el .env local).
    jwt_public_key    = replace(trimspace(replace(var.jwt_public_key, "\r", "")), "\n", "\\n")
    host_identity     = local.hosts.identity
    host_vehicle      = local.hosts.vehicle
    host_alert        = local.hosts.alert
    host_notification = local.hosts.notification
    host_benefits     = local.hosts.benefits
  }

  env = {
    for s in concat(keys(local.services), ["core"]) : s => {
      for line in split("\n", replace(templatefile("${path.module}/config/${s}.env", local.template_vars), "\r", "")) :
      regex("^([A-Z0-9_]+)=", line)[0] => substr(line, length(regex("^([A-Z0-9_]+)=", line)[0]) + 1, -1)
      if can(regex("^[A-Z0-9_]+=", line))
    }
  }

  secret_refs = {
    for s in concat(keys(local.services), ["core"]) : s => concat(
      [for k in local.infra_secret_keys[s] : { name = k, valueFrom = "${aws_secretsmanager_secret.infra[s].arn}:${k}::" }],
      [for k in try(local.services[s].app_keys, []) : { name = k, valueFrom = "${aws_secretsmanager_secret.app[s].arn}:${k}::" }],
    )
  }
}
