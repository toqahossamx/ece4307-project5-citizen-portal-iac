data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

resource "aws_iam_instance_profile" "jump" {
  name = "${var.name}-jump-profile"
  role = aws_iam_role.service["jump"].name
}

resource "aws_instance" "jump" {
  ami                         = data.aws_ssm_parameter.al2023.insecure_value
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.public[0].id
  vpc_security_group_ids      = [aws_security_group.tier["jump"].id]
  iam_instance_profile        = aws_iam_instance_profile.jump.name
  associate_public_ip_address = true
  user_data                   = templatefile("${path.module}/jump-user-data.sh.tftpl", { region = var.region, name = var.name })
  metadata_options {
    http_tokens = "required"
  }
  root_block_device {
    encrypted = true
  }
  tags = { Name = "${var.name}-jump" }
  lifecycle {
    ignore_changes = [ami] # do not rebuild the server when Amazon publishes a new image
  }
  depends_on = [aws_route_table_association.public, aws_iam_role_policy_attachment.service, aws_vpc_security_group_egress_rule.out]
}
