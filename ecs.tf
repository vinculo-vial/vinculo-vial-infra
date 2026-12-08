resource "aws_ecs_cluster" "main" {
  name = local.name

  setting {
    name  = "containerInsights"
    value = "disabled"
  }
}

resource "aws_ecs_cluster_capacity_providers" "main" {
  cluster_name       = aws_ecs_cluster.main.name
  capacity_providers = ["FARGATE"]

  default_capacity_provider_strategy {
    capacity_provider = "FARGATE"
    weight            = 1
  }
}

resource "aws_cloudwatch_log_group" "task" {
  for_each          = toset(local.task_sg_names)
  name              = "/ecs/${local.name}/${each.key}"
  retention_in_days = var.log_retention_days
}

locals {
  log_config = {
    for s in local.task_sg_names : s => {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.task[s].name
        "awslogs-region"        = var.aws_region
        "awslogs-stream-prefix" = s
      }
    }
  }

  # Las imágenes de Notification (scratch) y de Kong leen credenciales de un archivo.
  # Un contenedor previo lo escribe desde Secrets Manager en un volumen efímero.
  secret_file_container = {
    for s, svc in local.services : s => {
      name      = "secret-files"
      image     = "public.ecr.aws/docker/library/busybox:1.37"
      essential = false
      command = [
        "sh", "-c",
        "printf '%s' \"$FILE_CONTENT\" > /secrets/${svc.file.filename} && chmod 0444 /secrets/${svc.file.filename}",
      ]
      secrets     = [{ name = "FILE_CONTENT", valueFrom = aws_secretsmanager_secret.file[svc.file.secret].arn }]
      mountPoints = [{ sourceVolume = "secret-files", containerPath = "/secrets", readOnly = false }]
      logConfiguration = merge(local.log_config[s], {
        options = merge(local.log_config[s].options, { "awslogs-stream-prefix" = "secret-files" })
      })
    } if svc.file != null
  }
}

# ── Servicios permanentes ─────────────────────────────────────────────────────

resource "aws_ecs_task_definition" "svc" {
  for_each = local.services

  family                   = "${local.name}-${each.key}"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = local.task_sizes[each.key].cpu
  memory                   = local.task_sizes[each.key].memory
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = try(aws_iam_role.task[each.key].arn, null)

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  dynamic "volume" {
    for_each = each.value.file == null ? [] : [each.value.file]
    content {
      name = "secret-files"
    }
  }

  container_definitions = jsonencode(concat(
    each.value.file == null ? [] : [local.secret_file_container[each.key]],
    [{
      name         = each.key
      image        = local.images[each.key]
      essential    = true
      stopTimeout  = each.value.stop_timeout
      portMappings = [for p in each.value.ports : { containerPort = p, protocol = "tcp" }]
      environment  = [for k, v in local.env[each.key] : { name = k, value = v }]
      secrets      = local.secret_refs[each.key]
      mountPoints = each.value.file == null ? [] : [
        { sourceVolume = "secret-files", containerPath = each.value.file.mount, readOnly = true },
      ]
      dependsOn = each.value.file == null ? [] : [
        { containerName = "secret-files", condition = "SUCCESS" },
      ]
      logConfiguration = local.log_config[each.key]
    }],
  ))
}

resource "aws_ecs_service" "svc" {
  for_each = local.services

  name            = each.key
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.svc[each.key].arn
  desired_count   = var.start_services && !var.hibernate ? lookup(var.desired_counts, each.key, 1) : 0
  launch_type     = "FARGATE"
  propagate_tags  = "SERVICE"

  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets          = aws_subnet.private[*].id
    security_groups  = [aws_security_group.task[each.key].id]
    assign_public_ip = false
  }

  dynamic "service_registries" {
    for_each = contains(local.kong_upstreams, each.key) ? [each.key] : []
    content {
      registry_arn = aws_service_discovery_service.svc[each.key].arn
    }
  }

  dynamic "load_balancer" {
    for_each = each.key == "gateway" ? [each.key] : []
    content {
      target_group_arn = aws_lb_target_group.gateway.arn
      container_name   = "gateway"
      container_port   = 8000
    }
  }

  health_check_grace_period_seconds = each.key == "gateway" ? 60 : null

  depends_on = [
    aws_lb_listener.http,
    aws_iam_role_policy.execution,
    aws_secretsmanager_secret_version.infra,
  ]
}

# ── Tareas que se corren a demanda (scripts/ejecutar-tarea.ps1 y tunel-admin.ps1) ──

# Core: declara la topología de RabbitMQ y crea/configura los buckets. Termina solo.
resource "aws_ecs_task_definition" "core" {
  family                   = "${local.name}-core"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = local.task_sizes.core.cpu
  memory                   = local.task_sizes.core.memory
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task["core"].arn

  container_definitions = jsonencode([{
    name             = "core"
    image            = local.images.core
    essential        = true
    environment      = [for k, v in local.env.core : { name = k, value = v }]
    secrets          = local.secret_refs.core
    logConfiguration = local.log_config.core
  }])
}

# db-init: crea (o actualiza) el usuario y la base de cada servicio. Idempotente.
resource "aws_ecs_task_definition" "db_init" {
  family                   = "${local.name}-db-init"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.execution.arn

  container_definitions = jsonencode([{
    name       = "db-init"
    image      = "public.ecr.aws/docker/library/postgres:${var.postgres_version}-alpine"
    essential  = true
    entryPoint = ["sh", "-c"]
    command    = [replace(file("${path.module}/files/db-init.sh"), "\r", "")]
    environment = [
      { name = "PGHOST", value = aws_db_instance.main.address },
      { name = "PGPORT", value = tostring(aws_db_instance.main.port) },
      { name = "PGUSER", value = aws_db_instance.main.username },
      { name = "PGDATABASE", value = "postgres" },
      { name = "PGSSLMODE", value = "require" },
      { name = "SERVICES", value = join(" ", local.db_services) },
    ]
    secrets = concat(
      [{ name = "PGPASSWORD", valueFrom = "${aws_secretsmanager_secret.db_init.arn}:MASTER_PASSWORD::" }],
      [for s in local.db_services : { name = "PW_${s}", valueFrom = "${aws_secretsmanager_secret.db_init.arn}:PW_${s}::" }],
    )
    logConfiguration = local.log_config["db-init"]
  }])
}

# ops: contenedor vacío para abrir un túnel por SSM hacia los puertos de administración.
resource "aws_ecs_task_definition" "ops" {
  family                   = "${local.name}-ops"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task["ops"].arn

  container_definitions = jsonencode([{
    name             = "ops"
    image            = "public.ecr.aws/docker/library/alpine:3.22"
    essential        = true
    command          = ["sleep", "3600"]
    linuxParameters  = { initProcessEnabled = true }
    logConfiguration = local.log_config.ops
  }])
}
