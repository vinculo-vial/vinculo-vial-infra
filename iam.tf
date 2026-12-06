# Rol de ejecución (lo usa ECS para bajar imágenes, leer secretos y escribir logs)
# y un rol de tarea por servicio que habla con AWS. Reemplazan a los usuarios IAM
# con claves del .env: los SDK los toman solos de la cadena estándar.

data "aws_iam_policy_document" "ecs_tasks_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "execution" {
  name               = "${local.name}-ecs-execution"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

resource "aws_iam_role_policy_attachment" "execution" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

data "aws_iam_policy_document" "execution" {
  statement {
    sid       = "ReadSecrets"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = ["arn:aws:secretsmanager:${var.aws_region}:${local.account_id}:secret:${local.secret_prefix}/*"]
  }

  # Primera bajada de cada imagen a través del pull-through cache.
  statement {
    sid       = "PullThroughCache"
    actions   = ["ecr:BatchImportUpstreamImage", "ecr:CreateRepository"]
    resources = ["arn:aws:ecr:${var.aws_region}:${local.account_id}:repository/${aws_ecr_pull_through_cache_rule.dockerhub.ecr_repository_prefix}/*"]
  }
}

resource "aws_iam_role_policy" "execution" {
  name   = "secrets-and-images"
  role   = aws_iam_role.execution.id
  policy = data.aws_iam_policy_document.execution.json
}

# ── Roles de tarea ────────────────────────────────────────────────────────────
# Permisos tomados de los README de Core y Audit.

locals {
  evidence_arn = "arn:aws:s3:::${local.evidence_bucket}"
  audit_arn    = "arn:aws:s3:::${local.audit_bucket}"

  task_policies = {
    core = [
      {
        actions   = ["s3:CreateBucket", "s3:PutBucketVersioning", "s3:PutBucketObjectLockConfiguration"]
        resources = [local.evidence_arn, local.audit_arn]
      },
      {
        actions = [
          "s3:ListBucket",
          "s3:PutBucketPublicAccessBlock", "s3:GetBucketPublicAccessBlock",
          "s3:PutEncryptionConfiguration", "s3:GetEncryptionConfiguration",
          "s3:PutLifecycleConfiguration", "s3:GetLifecycleConfiguration",
          "s3:GetBucketVersioning", "s3:GetBucketObjectLockConfiguration",
        ]
        resources = [local.evidence_arn, local.audit_arn]
      },
    ]
    alert = [
      {
        actions   = ["s3:PutObject", "s3:GetObject", "s3:DeleteObject", "s3:PutObjectTagging"]
        resources = ["${local.evidence_arn}/alerts/*"]
      },
      { actions = ["s3:ListBucket"], resources = [local.evidence_arn] },
    ]
    ia = [
      { actions = ["s3:GetObject"], resources = ["${local.evidence_arn}/alerts/*/original/*"] },
      { actions = ["s3:PutObject"], resources = ["${local.evidence_arn}/alerts/*/redacted/*"] },
      { actions = ["s3:ListBucket"], resources = [local.evidence_arn] },
    ]
    audit = [
      { actions = ["s3:GetObject"], resources = ["${local.evidence_arn}/alerts/*/redacted/*"] },
      {
        actions = [
          "s3:PutObject", "s3:GetObject", "s3:DeleteObjectVersion",
          "s3:PutObjectRetention", "s3:GetObjectRetention",
          "s3:PutObjectLegalHold", "s3:GetObjectLegalHold",
        ]
        resources = ["${local.audit_arn}/*"]
      },
      { actions = ["s3:ListBucket", "s3:ListBucketVersions"], resources = [local.evidence_arn, local.audit_arn] },
    ]
    # Túnel por SSM (ECS Exec) hacia los puertos de administración.
    ops = [
      {
        actions = [
          "ssmmessages:CreateControlChannel", "ssmmessages:CreateDataChannel",
          "ssmmessages:OpenControlChannel", "ssmmessages:OpenDataChannel",
        ]
        resources = ["*"]
      },
    ]
  }
}

resource "aws_iam_role" "task" {
  for_each           = local.task_policies
  name               = "${local.name}-${each.key}-task"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

data "aws_iam_policy_document" "task" {
  for_each = local.task_policies

  dynamic "statement" {
    for_each = each.value
    content {
      actions   = statement.value.actions
      resources = statement.value.resources
    }
  }
}

resource "aws_iam_role_policy" "task" {
  for_each = local.task_policies
  name     = "service"
  role     = aws_iam_role.task[each.key].id
  policy   = data.aws_iam_policy_document.task[each.key].json
}
