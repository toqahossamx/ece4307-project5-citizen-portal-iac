# ---------- Step 1: one group, one user and one scoped policy per role ----------
locals {
  repo_arn = aws_ecr_repository.app.arn
  svc_arn  = "arn:aws:ecs:${var.region}:${local.account}:service/${var.name}-cluster/${var.name}-citizen-svc"
  role_policies = {
    frontend = [
      { Effect = "Allow", Action = ["s3:ListBucket", "s3:GetBucketLocation"], Resource = [aws_s3_bucket.assets.arn] },
      { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], Resource = ["${aws_s3_bucket.assets.arn}/assets/*"] },
      { Effect = "Deny", Action = ["rds:*", "ecs:*", "ssm:*"], Resource = ["*"] },
    ]
    backend = [
      { Effect = "Allow", Action = ["ecr:GetAuthorizationToken"], Resource = ["*"] },
      { Effect = "Allow", Action = ["ecr:BatchCheckLayerAvailability", "ecr:BatchGetImage", "ecr:CompleteLayerUpload", "ecr:DescribeImages", "ecr:GetDownloadUrlForLayer", "ecr:InitiateLayerUpload", "ecr:ListImages", "ecr:PutImage", "ecr:UploadLayerPart"], Resource = [local.repo_arn] },
      { Effect = "Allow", Action = ["ecs:DescribeServices", "ecs:UpdateService"], Resource = [local.svc_arn] },
      { Effect = "Allow", Action = ["logs:DescribeLogStreams", "logs:FilterLogEvents", "logs:GetLogEvents"], Resource = ["${aws_cloudwatch_log_group.app.arn}:*"] },
    ]
    dba = [
      { Effect = "Allow", Action = ["rds:Describe*", "ec2:DescribeInstances", "ssm:DescribeInstanceInformation", "ssm:DescribeSessions", "ssm:GetConnectionStatus"], Resource = ["*"] },
      { Effect = "Allow", Action = ["rds:ModifyDBInstance"], Resource = [aws_db_instance.main.arn] },
      { Effect = "Allow", Action = ["ssm:StartSession"], Resource = [aws_instance.jump.arn, "arn:aws:ssm:${var.region}:${local.account}:document/SSM-SessionManagerRunShell"] },
      { Effect = "Allow", Action = ["ssm:TerminateSession", "ssm:ResumeSession"], Resource = ["arn:aws:ssm:*:*:session/$${aws:username}-*"] },
    ]
    secops = [
      { Effect = "Allow", Action = ["ec2:Describe*", "elasticloadbalancing:Describe*", "cloudwatch:Describe*", "cloudwatch:Get*", "cloudwatch:List*"], Resource = ["*"] },
      { Effect = "Allow", Action = ["budgets:ViewBudget"], Resource = [aws_budgets_budget.guard.arn] },
    ]
  }
  roles = toset(["frontend", "backend", "dba", "secops"])
}

resource "aws_iam_group" "role" {
  for_each = local.roles
  name     = "${var.name}-${each.key}-group"
}

resource "aws_iam_user" "role" {
  for_each      = local.roles
  name          = "${var.name}-${each.key}-user"
  force_destroy = true
}

resource "aws_iam_user_group_membership" "role" {
  for_each = local.roles
  user     = aws_iam_user.role[each.key].name
  groups   = [aws_iam_group.role[each.key].name]
}

resource "aws_iam_group_policy" "role" {
  for_each = local.roles
  name     = "${var.name}-${each.key}-policy"
  group    = aws_iam_group.role[each.key].name
  policy   = jsonencode({ Version = "2012-10-17", Statement = local.role_policies[each.key] })
}

# Permit and deny proof: AWS's own policy simulator evaluates every user.
locals {
  permission_tests = {
    "frontend lists website assets"  = { user = "frontend", action = "s3:ListBucket", resource = aws_s3_bucket.assets.arn, allow = true }
    "frontend changes the database"  = { user = "frontend", action = "rds:ModifyDBInstance", resource = aws_db_instance.main.arn, allow = false }
    "backend updates the app"        = { user = "backend", action = "ecs:UpdateService", resource = local.svc_arn, allow = true }
    "backend changes the database"   = { user = "backend", action = "rds:ModifyDBInstance", resource = aws_db_instance.main.arn, allow = false }
    "dba changes the database"       = { user = "dba", action = "rds:ModifyDBInstance", resource = aws_db_instance.main.arn, allow = true }
    "dba lists website assets"       = { user = "dba", action = "s3:ListBucket", resource = aws_s3_bucket.assets.arn, allow = false }
    "secops reads security groups"   = { user = "secops", action = "ec2:DescribeSecurityGroups", resource = "*", allow = true }
    "secops creates security groups" = { user = "secops", action = "ec2:CreateSecurityGroup", resource = "*", allow = false }
  }
}

data "aws_iam_principal_policy_simulation" "test" {
  for_each          = local.permission_tests
  policy_source_arn = aws_iam_user.role[each.value.user].arn
  action_names      = [each.value.action]
  resource_arns     = each.value.resource == "*" ? null : [each.value.resource]
  depends_on        = [aws_iam_group_policy.role, aws_iam_user_group_membership.role]
}

# ---------- Service roles ----------
locals {
  service_roles = {
    ecs-exec = "ecs-tasks.amazonaws.com"
    ecs-task = "ecs-tasks.amazonaws.com"
    jump     = "ec2.amazonaws.com"
    lambda   = "lambda.amazonaws.com"
  }
  managed_policies = {
    ecs-exec = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
    jump     = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
    lambda   = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
  }
  ssm = "arn:aws:ssm:${var.region}:${local.account}:parameter/${var.name}"
  inline_policies = {
    ecs-exec = [{ Effect = "Allow", Action = ["ssm:GetParameters"], Resource = ["${local.ssm}/db_pass", "${local.ssm}/signing_key_b64", "${local.ssm}/kiosk_key"] }]
    ecs-task = [
      { Effect = "Allow", Action = ["s3:GetObject"], Resource = ["${aws_s3_bucket.assets.arn}/assets/*"] },
      { Effect = "Allow", Action = ["s3:PutObject", "s3:GetObject", "s3:GetObjectVersion"], Resource = ["${aws_s3_bucket.worm.arn}/digests/*"] },
      { Effect = "Allow", Action = ["s3:ListBucketVersions"], Resource = [aws_s3_bucket.worm.arn] },
    ]
    jump   = [{ Effect = "Allow", Action = ["ssm:GetParameter"], Resource = ["${local.ssm}/db_host", "${local.ssm}/db_pass"] }]
    lambda = [{ Effect = "Allow", Action = ["s3:PutObject"], Resource = ["${aws_s3_bucket.assets.arn}/incidents/*"] }]
  }
}

resource "aws_iam_role" "service" {
  for_each = local.service_roles
  name     = "${var.name}-${each.key}-role"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Principal = { Service = each.value }, Action = "sts:AssumeRole" }]
  })
}

resource "aws_iam_role_policy_attachment" "service" {
  for_each   = local.managed_policies
  role       = aws_iam_role.service[each.key].name
  policy_arn = each.value
}

resource "aws_iam_role_policy" "service" {
  for_each = toset(keys(local.service_roles))
  name     = "scoped"
  role     = aws_iam_role.service[each.key].name
  policy   = jsonencode({ Version = "2012-10-17", Statement = local.inline_policies[each.key] })
}

# ---------- Budget ----------
resource "aws_budgets_budget" "guard" {
  name         = "${var.name}-lab-credit-guard"
  budget_type  = "COST"
  limit_amount = "5"
  limit_unit   = "USD"
  time_unit    = "MONTHLY"
  dynamic "notification" {
    for_each = [50, 100]
    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      notification_type          = "ACTUAL"
      subscriber_email_addresses = [var.alert_email]
    }
  }
}
