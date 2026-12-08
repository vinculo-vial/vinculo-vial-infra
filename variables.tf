variable "aws_region" {
  description = "Región de todo el despliegue."
  type        = string
  default     = "us-east-1"
}

variable "environment" {
  description = "Nombre corto del entorno; entra en el nombre de cada recurso."
  type        = string
  default     = "prod"

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{1,9}$", var.environment))
    error_message = "Solo minúsculas y dígitos, de 2 a 10 caracteres."
  }
}

variable "vpc_cidr" {
  description = "Rango de la VPC. Kong confía en este rango para leer la IP real del cliente."
  type        = string
  default     = "10.40.0.0/16"
}

# ── Imágenes ──────────────────────────────────────────────────────────────────

variable "dockerhub_namespace" {
  description = "Usuario de Docker Hub donde CI publica las imágenes."
  type        = string
  default     = "felaufernandezbottaro"
}

variable "dockerhub_username" {
  description = "Usuario con el que ECR baja las imágenes de Docker Hub (pull-through cache)."
  type        = string
}

variable "dockerhub_token" {
  description = "Access token de Docker Hub de solo lectura. Pasarlo como TF_VAR_dockerhub_token."
  type        = string
  sensitive   = true
}

variable "image_tags" {
  description = "Versión desplegada de cada servicio (el tag de Docker Hub, sin la v). No usar latest: ECR refresca un tag como mucho cada 24 h."
  type        = map(string)

  validation {
    condition = alltrue([
      for s in ["gateway", "identity", "vehicle", "alert", "notification", "audit", "benefits", "ia", "core"] :
      contains(keys(var.image_tags), s)
    ])
    error_message = "Faltan tags: se necesitan gateway, identity, vehicle, alert, notification, audit, benefits, ia y core."
  }

  validation {
    condition     = !contains(values(var.image_tags), "latest")
    error_message = "Fijá versiones (por ejemplo 1.0.0); latest no se actualiza de forma predecible con el pull-through cache."
  }
}

# ── Claves públicas y configuración compartida ───────────────────────────────

variable "jwt_public_key" {
  description = "Clave pública RS256 de Identity, en PEM (multilínea o con \\n literales). La usa Kong."
  type        = string
}

variable "ia_hpke_public_key" {
  description = "Clave pública HPKE de IA (base64). La usa Vehicle y tiene que coincidir con la de la app."
  type        = string
}

variable "audit_public_key" {
  description = "Clave pública X25519 de Audit (base64), generada con audit-keygen."
  type        = string
}

variable "audit_key_id" {
  description = "Id corto de la clave de Audit (por ejemplo 2026-12)."
  type        = string
}

variable "attestation_source" {
  description = "Origen de la atestación en Kong: google (Play Integrity) o mock."
  type        = string
  default     = "google"

  validation {
    condition     = contains(["google", "mock"], var.attestation_source)
    error_message = "Valores posibles: google o mock."
  }
}

# ── Email ─────────────────────────────────────────────────────────────────────

variable "ses_sender_email" {
  description = "Remitente de los emails. SES le manda un enlace de verificación al crearlo."
  type        = string
}

variable "ses_sender_name" {
  description = "Nombre visible del remitente."
  type        = string
  default     = "Vinculo Vial"
}

# ── Exposición ────────────────────────────────────────────────────────────────

variable "certificate_arn" {
  description = "Certificado de ACM para HTTPS en el balanceador. Sin él, el balanceador escucha solo HTTP (no apto para la app)."
  type        = string
  default     = null
}

# ── Capacidad ─────────────────────────────────────────────────────────────────

variable "start_services" {
  description = "false deja todos los servicios en 0 tareas (primer apply, antes de cargar los secretos)."
  type        = bool
  default     = true
}

variable "hibernate" {
  description = "true destruye el broker y el NAT y deja los servicios en 0. Se conservan RDS, secretos, ALB y DNS."
  type        = bool
  default     = false
}

variable "desired_counts" {
  description = "Tareas por servicio. El que no figura corre con 1."
  type        = map(number)
  default     = {}
}

variable "task_sizes" {
  description = "CPU (unidades) y memoria (MiB) por servicio; pisa los valores de locals.tf."
  type = map(object({
    cpu    = number
    memory = number
  }))
  default = {}
}

variable "db_instance_class" {
  description = "Clase de la instancia de RDS. El plan Free de AWS solo admite db.t4g.micro y db.t3.micro."
  type        = string
  default     = "db.t4g.micro"
}

variable "db_backup_retention_days" {
  description = "Días de backups automáticos de RDS. El plan Free limita este valor; 0 los desactiva."
  type        = number
  default     = 1
}

variable "db_multi_az" {
  description = "Réplica en espera en otra zona (duplica el costo de RDS)."
  type        = bool
  default     = false
}

variable "postgres_version" {
  description = "Versión mayor de PostgreSQL."
  type        = string
  default     = "17"
}

variable "mq_instance_type" {
  description = "Tipo de instancia de Amazon MQ."
  type        = string
  default     = "mq.m7g.medium"
}

variable "mq_engine_version" {
  description = "Versión de RabbitMQ (la misma serie que el compose local)."
  type        = string
  default     = "3.13"
}

variable "deletion_protection" {
  description = "Protege RDS y el balanceador contra un destroy accidental."
  type        = bool
  default     = true
}

variable "log_retention_days" {
  description = "Días que CloudWatch conserva los logs de cada servicio."
  type        = number
  default     = 30
}
