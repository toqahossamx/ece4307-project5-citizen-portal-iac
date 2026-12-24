resource "aws_sns_topic" "ops" {
  name = "${var.name}-ops-alerts"
}

resource "aws_sns_topic_subscription" "email" {
  topic_arn = aws_sns_topic.ops.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

data "archive_file" "lambda" {
  type        = "zip"
  source_file = "${path.module}/lambda_alert.py"
  output_path = "${path.module}/lambda.zip"
}

resource "aws_cloudwatch_log_group" "lambda" {
  name              = "/aws/lambda/${var.name}-alert-handler"
  retention_in_days = 7
}

resource "aws_lambda_function" "alert" {
  function_name    = "${var.name}-alert-handler"
  role             = aws_iam_role.service["lambda"].arn
  runtime          = "python3.13"
  handler          = "lambda_alert.handler"
  timeout          = 15
  filename         = data.archive_file.lambda.output_path
  source_code_hash = data.archive_file.lambda.output_base64sha256
  environment {
    variables = { ASSET_BUCKET = aws_s3_bucket.assets.id }
  }
  depends_on = [aws_cloudwatch_log_group.lambda]
}

resource "aws_lambda_permission" "sns" {
  statement_id  = "sns"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.alert.function_name
  principal     = "sns.amazonaws.com"
  source_arn    = aws_sns_topic.ops.arn
}

resource "aws_sns_topic_subscription" "lambda" {
  topic_arn  = aws_sns_topic.ops.arn
  protocol   = "lambda"
  endpoint   = aws_lambda_function.alert.arn
  depends_on = [aws_lambda_permission.sns]
}

resource "aws_cloudwatch_log_metric_filter" "integrity" {
  name           = "${var.name}-integrity-breach"
  log_group_name = aws_cloudwatch_log_group.app.name
  pattern        = "\"INTEGRITY_BREACH\""
  metric_transformation {
    name      = "IntegrityBreach"
    namespace = var.name
    value     = "1"
  }
}

locals {
  lb = aws_lb.app.arn_suffix
  tg = aws_lb_target_group.app.arn_suffix
  alarms = {
    "5xx"     = { namespace = "AWS/ApplicationELB", metric = "HTTPCode_Target_5XX_Count", stat = "Sum", dims = { LoadBalancer = local.lb } }
    unhealthy = { namespace = "AWS/ApplicationELB", metric = "UnHealthyHostCount", stat = "Maximum", dims = { LoadBalancer = local.lb, TargetGroup = local.tg } }
    integrity = { namespace = var.name, metric = "IntegrityBreach", stat = "Sum", dims = {} }
  }
}

resource "aws_cloudwatch_metric_alarm" "ops" {
  for_each            = local.alarms
  alarm_name          = "${var.name}-${each.key}-alarm"
  namespace           = each.value.namespace
  metric_name         = each.value.metric
  statistic           = each.value.stat
  dimensions          = each.value.dims
  period              = 60
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.ops.arn]
}

resource "aws_cloudwatch_dashboard" "portal" {
  dashboard_name = "${var.name}-portal"
  dashboard_body = jsonencode({ widgets = [
    { type = "metric", x = 0, y = 0, width = 12, height = 6, properties = { region = var.region, title = "Requests and responses", stat = "Sum", period = 60, metrics = [
      ["AWS/ApplicationELB", "RequestCount", "LoadBalancer", local.lb],
      ["AWS/ApplicationELB", "HTTPCode_Target_2XX_Count", "LoadBalancer", local.lb],
      ["AWS/ApplicationELB", "HTTPCode_Target_4XX_Count", "LoadBalancer", local.lb],
      ["AWS/ApplicationELB", "HTTPCode_Target_5XX_Count", "LoadBalancer", local.lb],
    ] } },
    { type = "metric", x = 12, y = 0, width = 12, height = 6, properties = { region = var.region, title = "Healthy containers", stat = "Minimum", period = 60, metrics = [
      ["AWS/ApplicationELB", "HealthyHostCount", "TargetGroup", local.tg, "LoadBalancer", local.lb],
    ] } },
    { type = "metric", x = 0, y = 6, width = 12, height = 6, properties = { region = var.region, title = "CPU and memory %", stat = "Average", period = 60, metrics = [
      ["AWS/ECS", "CPUUtilization", "ServiceName", aws_ecs_service.app.name, "ClusterName", aws_ecs_cluster.main.name],
      ["AWS/ECS", "MemoryUtilization", "ServiceName", aws_ecs_service.app.name, "ClusterName", aws_ecs_cluster.main.name],
    ] } },
    { type = "metric", x = 12, y = 6, width = 12, height = 6, properties = { region = var.region, title = "Ledger tampering detected", stat = "Sum", period = 60, metrics = [
      [var.name, "IntegrityBreach"],
    ] } },
  ] })
}
