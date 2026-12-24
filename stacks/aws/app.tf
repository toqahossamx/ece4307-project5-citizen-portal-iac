# ---------- Certificate and DNS ----------
resource "aws_acm_certificate" "app" {
  domain_name       = local.host
  validation_method = "DNS"
  lifecycle {
    create_before_destroy = true
  }
}

locals {
  validation = one(aws_acm_certificate.app.domain_validation_options)
}

resource "cloudflare_dns_record" "validation" {
  zone_id = var.cloudflare_zone_id
  name    = trimsuffix(local.validation.resource_record_name, ".")
  type    = local.validation.resource_record_type
  content = trimsuffix(local.validation.resource_record_value, ".")
  ttl     = 60
  proxied = false
}

resource "aws_acm_certificate_validation" "app" {
  certificate_arn = aws_acm_certificate.app.arn
  depends_on      = [cloudflare_dns_record.validation]
}

resource "cloudflare_dns_record" "app" {
  zone_id = var.cloudflare_zone_id
  name    = local.host
  type    = "CNAME"
  content = aws_lb.app.dns_name
  ttl     = 1
  proxied = true
}

# ---------- Load balancer: 403 unless Cloudflare added the secret header ----------
resource "aws_lb" "app" {
  name                       = "${var.name}-alb"
  load_balancer_type         = "application"
  subnets                    = aws_subnet.public[*].id
  security_groups            = [aws_security_group.tier["alb"].id]
  drop_invalid_header_fields = true
  depends_on                 = [aws_internet_gateway.main]
}

resource "aws_lb_target_group" "app" {
  name                 = "${var.name}-tg"
  port                 = 8080
  protocol             = "HTTP"
  target_type          = "ip"
  vpc_id               = aws_vpc.main.id
  deregistration_delay = 20
  health_check {
    path              = "/health"
    interval          = 15
    healthy_threshold = 2
  }
}

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.app.arn
  port              = 443
  protocol          = "HTTPS"
  certificate_arn   = aws_acm_certificate_validation.app.certificate_arn
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09" # accepts post-quantum key exchange
  default_action {
    type = "fixed-response"
    fixed_response {
      content_type = "text/plain"
      message_body = "Forbidden"
      status_code  = "403"
    }
  }
}

resource "aws_lb_listener_rule" "from_cloudflare" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 1
  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app.arn
  }
  condition {
    http_header {
      http_header_name = "X-Origin-Secret"
      values           = [random_password.origin.result]
    }
  }
}

# ---------- ECS Fargate ----------
resource "aws_cloudwatch_log_group" "app" {
  name              = "/ecs/${var.name}-citizen-portal"
  retention_in_days = 7
}

resource "aws_ecs_cluster" "main" {
  name = "${var.name}-cluster"
}

resource "aws_ecs_task_definition" "app" {
  family                   = "${var.name}-citizen-task"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.service["ecs-exec"].arn
  task_role_arn            = aws_iam_role.service["ecs-task"].arn
  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }
  container_definitions = jsonencode([{
    name         = "portal"
    image        = "${aws_ecr_repository.app.repository_url}:${var.image_tag}"
    essential    = true
    portMappings = [{ containerPort = 8080, hostPort = 8080, protocol = "tcp" }]
    environment = [for k, v in {
      CLOUD_NAME         = "AWS ${var.region}"
      DB_HOST            = aws_db_instance.main.address
      DB_USER            = aws_db_instance.main.username
      DB_NAME            = aws_db_instance.main.db_name
      ASSET_BUCKET       = aws_s3_bucket.assets.id
      WORM_BUCKET        = aws_s3_bucket.worm.id
      PUBLIC_URL         = "https://${local.host}"
      AWS_DEFAULT_REGION = var.region
    } : { name = k, value = v }]
    secrets = [for k, v in {
      DB_PASS         = "db_pass"
      SIGNING_KEY_B64 = "signing_key_b64"
      KIOSK_KEY       = "kiosk_key"
    } : { name = k, valueFrom = aws_ssm_parameter.secret[v].arn }]
    healthCheck = {
      command     = ["CMD", "python", "-c", "import urllib.request; urllib.request.urlopen('http://localhost:8080/health', timeout=4)"]
      interval    = 30
      timeout     = 5
      retries     = 3
      startPeriod = 60
    }
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.app.name
        awslogs-region        = var.region
        awslogs-stream-prefix = "portal"
      }
    }
  }])
}

resource "aws_ecs_service" "app" {
  name                              = "${var.name}-citizen-svc"
  cluster                           = aws_ecs_cluster.main.id
  task_definition                   = aws_ecs_task_definition.app.arn
  desired_count                     = var.desired_count
  launch_type                       = "FARGATE"
  health_check_grace_period_seconds = 60
  wait_for_steady_state             = true
  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }
  network_configuration {
    subnets          = aws_subnet.public[*].id
    security_groups  = [aws_security_group.tier["app"].id]
    assign_public_ip = true # avoids a NAT gateway; inbound is still limited to the load balancer
  }
  load_balancer {
    target_group_arn = aws_lb_target_group.app.arn
    container_name   = "portal"
    container_port   = 8080
  }
  depends_on = [
    aws_lb_listener_rule.from_cloudflare, aws_iam_role_policy.service, aws_iam_role_policy_attachment.service,
    aws_route_table_association.public, aws_vpc_security_group_egress_rule.out,
    aws_vpc_security_group_ingress_rule.app_from_alb, aws_vpc_security_group_ingress_rule.db,
  ]
}
