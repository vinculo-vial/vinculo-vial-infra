# Un security group por servicio y reglas explícitas de quién llega a cada puerto.

locals {
  task_sg_names = concat(keys(local.services), ["core", "db-init", "ops"])

  service_ingress = merge(
    # Kong → API pública de cada servicio.
    { for s in local.kong_upstreams : "gateway-${s}-8080" => { target = s, source = "gateway", port = 8080 } },
    # Alert → rutas /internal/* de Vehicle e Identity.
    {
      "alert-vehicle-8081"  = { target = "vehicle", source = "alert", port = 8081 }
      "alert-identity-8081" = { target = "identity", source = "alert", port = 8081 }
    },
    # Tarea de operación (túnel por SSM) → puertos de administración.
    { for s in local.admin_services : "ops-${s}-8082" => { target = s, source = "ops", port = 8082 } },
  )
}

resource "aws_security_group" "alb" {
  name        = "${local.name}-alb"
  description = "Balanceador publico"
  vpc_id      = aws_vpc.main.id
}

resource "aws_vpc_security_group_ingress_rule" "alb" {
  for_each          = toset(var.certificate_arn == null ? ["80"] : ["80", "443"])
  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = tonumber(each.key)
  to_port           = tonumber(each.key)
}

resource "aws_vpc_security_group_egress_rule" "alb_to_gateway" {
  for_each                     = toset(["8000", "8100"])
  security_group_id            = aws_security_group.alb.id
  referenced_security_group_id = aws_security_group.task["gateway"].id
  ip_protocol                  = "tcp"
  from_port                    = tonumber(each.key)
  to_port                      = tonumber(each.key)
}

resource "aws_security_group" "task" {
  for_each    = toset(local.task_sg_names)
  name        = "${local.name}-${each.key}"
  description = "Tareas de ${each.key}"
  vpc_id      = aws_vpc.main.id
}

resource "aws_vpc_security_group_egress_rule" "task" {
  for_each          = aws_security_group.task
  security_group_id = each.value.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

resource "aws_vpc_security_group_ingress_rule" "alb_to_gateway" {
  for_each                     = toset(["8000", "8100"])
  security_group_id            = aws_security_group.task["gateway"].id
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = tonumber(each.key)
  to_port                      = tonumber(each.key)
}

resource "aws_vpc_security_group_ingress_rule" "service" {
  for_each                     = local.service_ingress
  security_group_id            = aws_security_group.task[each.value.target].id
  referenced_security_group_id = aws_security_group.task[each.value.source].id
  ip_protocol                  = "tcp"
  from_port                    = each.value.port
  to_port                      = each.value.port
}

resource "aws_security_group" "rds" {
  name        = "${local.name}-rds"
  description = "PostgreSQL"
  vpc_id      = aws_vpc.main.id
}

resource "aws_vpc_security_group_ingress_rule" "rds" {
  for_each                     = toset(concat(local.db_services, ["db-init"]))
  security_group_id            = aws_security_group.rds.id
  referenced_security_group_id = aws_security_group.task[each.key].id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

resource "aws_security_group" "mq" {
  name        = "${local.name}-mq"
  description = "RabbitMQ (AMQPS)"
  vpc_id      = aws_vpc.main.id
}

resource "aws_vpc_security_group_ingress_rule" "mq" {
  for_each                     = toset(local.mq_services)
  security_group_id            = aws_security_group.mq.id
  referenced_security_group_id = aws_security_group.task[each.key].id
  ip_protocol                  = "tcp"
  from_port                    = 5671
  to_port                      = 5671
}
