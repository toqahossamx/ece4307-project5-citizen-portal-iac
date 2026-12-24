resource "aws_vpc" "main" {
  cidr_block           = "10.10.0.0/16"
  enable_dns_hostnames = true
  tags                 = { Name = "${var.name}-vpc" }
}

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "${var.name}-igw" }
}

resource "aws_subnet" "public" {
  count                   = 2
  vpc_id                  = aws_vpc.main.id
  cidr_block              = cidrsubnet(aws_vpc.main.cidr_block, 8, count.index)
  availability_zone       = local.azs[count.index]
  map_public_ip_on_launch = true
  tags                    = { Name = "${var.name}-public-${count.index + 1}" }
}

resource "aws_subnet" "private" {
  count             = 2
  vpc_id            = aws_vpc.main.id
  cidr_block        = cidrsubnet(aws_vpc.main.cidr_block, 8, 100 + count.index)
  availability_zone = local.azs[count.index]
  tags              = { Name = "${var.name}-private-${count.index + 1}" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }
  tags = { Name = "${var.name}-public" }
}

resource "aws_route_table" "private" { # no internet route: the database tier is isolated
  vpc_id = aws_vpc.main.id
  tags   = { Name = "${var.name}-private" }
}

resource "aws_route_table_association" "public" {
  count          = 2
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table_association" "private" {
  count          = 2
  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private.id
}

# ---------- Zero trust at the network layer: only Cloudflare may reach the load balancer ----------
data "http" "cloudflare_ips" {
  url = "https://www.cloudflare.com/ips-v4"
  lifecycle {
    postcondition {
      condition     = self.status_code == 200
      error_message = "Could not read Cloudflare's address list."
    }
  }
}

locals {
  cloudflare_cidrs = toset(compact([for c in split("\n", data.http.cloudflare_ips.response_body) : trimspace(c)]))
}

resource "aws_ec2_managed_prefix_list" "cloudflare" {
  name           = "${var.name}-cloudflare-v4"
  address_family = "IPv4"
  max_entries    = 20
  dynamic "entry" {
    for_each = local.cloudflare_cidrs
    content {
      cidr        = entry.value
      description = "Cloudflare"
    }
  }
}

resource "aws_security_group" "tier" {
  for_each    = { alb = "Load balancer", app = "ECS containers", jump = "SSM jump server", db = "Private database" }
  name        = "${var.name}-${each.key}-sg"
  description = each.value
  vpc_id      = aws_vpc.main.id
  tags        = { Name = "${var.name}-${each.key}-sg" }
}

resource "aws_vpc_security_group_egress_rule" "out" {
  for_each          = { for k, sg in aws_security_group.tier : k => sg.id if k != "db" }
  security_group_id = each.value
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_ingress_rule" "alb_from_cloudflare" {
  security_group_id = aws_security_group.tier["alb"].id
  prefix_list_id    = aws_ec2_managed_prefix_list.cloudflare.id
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_ingress_rule" "app_from_alb" {
  security_group_id            = aws_security_group.tier["app"].id
  referenced_security_group_id = aws_security_group.tier["alb"].id
  ip_protocol                  = "tcp"
  from_port                    = 8080
  to_port                      = 8080
}

resource "aws_vpc_security_group_ingress_rule" "db" { # the jump server itself has no inbound rule at all
  for_each                     = toset(["app", "jump"])
  security_group_id            = aws_security_group.tier["db"].id
  referenced_security_group_id = aws_security_group.tier[each.key].id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}
