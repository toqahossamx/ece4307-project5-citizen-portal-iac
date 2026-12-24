output "url" {
  value = "https://${local.host}"
}
output "registry" {
  value = aws_ecr_repository.app.repository_url
}
output "cluster" {
  value = aws_ecs_cluster.main.name
}
output "service" {
  value = aws_ecs_service.app.name
}
output "task_definition" {
  value = aws_ecs_task_definition.app.arn
}
output "alb_dns" {
  value = aws_lb.app.dns_name
}
output "jump_instance_id" {
  value = aws_instance.jump.id
}
output "database" {
  value = { public = aws_db_instance.main.publicly_accessible, encrypted = aws_db_instance.main.storage_encrypted }
}
output "permission_tests" {
  description = "Permit and deny proof for the four roles"
  value = { for k, t in local.permission_tests : k => format("%s (%s)",
    data.aws_iam_principal_policy_simulation.test[k].all_allowed ? "PERMITTED" : "DENIED",
    data.aws_iam_principal_policy_simulation.test[k].all_allowed == t.allow ? "as expected" : "UNEXPECTED")
  }
}
