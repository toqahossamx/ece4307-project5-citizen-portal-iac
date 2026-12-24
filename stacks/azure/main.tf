terraform {
  required_version = ">= 1.10"
  required_providers {
    azurerm = { source = "hashicorp/azurerm", version = "~> 4.0" }
    random  = { source = "hashicorp/random", version = "~> 3.6" }
    tls     = { source = "hashicorp/tls", version = "~> 4.0" }
    time    = { source = "hashicorp/time", version = "~> 0.12" }
  }
  backend "s3" {}
}

provider "azurerm" {
  resource_provider_registrations = "none" # bootstrap/azure.sh registers them once
  features {
    resource_group {
      prevent_deletion_if_contains_resources = false
    }
  }
}

variable "location" {
  type = string
}
variable "image_tag" {
  type = string
}
variable "name" {
  type    = string
  default = "p5iac"
}

locals {
  tags = { Project = "p5-citizen-portal-iac", Owner = "p5-team", Environment = "lab", ManagedBy = "terraform" }
}

resource "random_string" "suffix" {
  length  = 6
  upper   = false
  special = false
}
resource "random_password" "db" {
  length      = 24
  special     = false
  min_upper   = 2
  min_lower   = 2
  min_numeric = 2
}
resource "random_password" "kiosk" {
  length  = 48
  special = false
}
resource "tls_private_key" "signing" {
  algorithm = "ED25519"
}

resource "azurerm_resource_group" "main" {
  name     = "${var.name}-citizen-portal"
  location = var.location
  tags     = local.tags
}

# ---------- Network: one subnet for the app, one private subnet for the database ----------
resource "azurerm_virtual_network" "main" {
  name                = "${var.name}-vnet"
  location            = var.location
  resource_group_name = azurerm_resource_group.main.name
  address_space       = ["10.20.0.0/16"]
  tags                = local.tags
}

resource "azurerm_subnet" "apps" {
  name                 = "apps"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = ["10.20.0.0/23"]
  delegation {
    name = "containerapps"
    service_delegation {
      name    = "Microsoft.App/environments"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

resource "azurerm_subnet" "db" {
  name                 = "db"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = ["10.20.4.0/24"]
  delegation {
    name = "postgres"
    service_delegation {
      name    = "Microsoft.DBforPostgreSQL/flexibleServers"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

resource "azurerm_private_dns_zone" "db" {
  name                = "${var.name}.private.postgres.database.azure.com"
  resource_group_name = azurerm_resource_group.main.name
  tags                = local.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "db" {
  name                  = "${var.name}-db"
  resource_group_name   = azurerm_resource_group.main.name
  private_dns_zone_name = azurerm_private_dns_zone.db.name
  virtual_network_id    = azurerm_virtual_network.main.id
}

# ---------- Private PostgreSQL ----------
resource "azurerm_postgresql_flexible_server" "main" {
  name                          = "${var.name}-db-${random_string.suffix.result}"
  resource_group_name           = azurerm_resource_group.main.name
  location                      = var.location
  version                       = "16"
  sku_name                      = "B_Standard_B1ms"
  storage_mb                    = 32768
  backup_retention_days         = 7
  administrator_login           = "citizenadmin"
  administrator_password        = random_password.db.result
  delegated_subnet_id           = azurerm_subnet.db.id
  private_dns_zone_id           = azurerm_private_dns_zone.db.id
  public_network_access_enabled = false
  tags                          = local.tags
  lifecycle {
    ignore_changes = [zone]
  }
  depends_on = [azurerm_private_dns_zone_virtual_network_link.db]
}

resource "azurerm_postgresql_flexible_server_database" "main" {
  name      = "citizen_portal"
  server_id = azurerm_postgresql_flexible_server.main.id
}

# ---------- Container registry, read through a managed identity (no password) ----------
resource "azurerm_container_registry" "main" {
  name                = "${var.name}${random_string.suffix.result}"
  resource_group_name = azurerm_resource_group.main.name
  location            = var.location
  sku                 = "Basic"
  admin_enabled       = false
  tags                = local.tags
}

resource "azurerm_user_assigned_identity" "app" {
  name                = "${var.name}-app"
  resource_group_name = azurerm_resource_group.main.name
  location            = var.location
  tags                = local.tags
}

resource "azurerm_role_assignment" "pull" {
  scope                = azurerm_container_registry.main.id
  role_definition_name = "AcrPull"
  principal_id         = azurerm_user_assigned_identity.app.principal_id
  principal_type       = "ServicePrincipal"
}

resource "time_sleep" "role" { # a new role assignment needs a moment before it works
  create_duration = "60s"
  depends_on      = [azurerm_role_assignment.pull]
}

# ---------- App: Azure Container Apps ----------
resource "azurerm_log_analytics_workspace" "main" {
  name                = "${var.name}-logs"
  resource_group_name = azurerm_resource_group.main.name
  location            = var.location
  sku                 = "PerGB2018"
  retention_in_days   = 30
  tags                = local.tags
}

resource "azurerm_container_app_environment" "main" {
  name                       = "${var.name}-env"
  resource_group_name        = azurerm_resource_group.main.name
  location                   = var.location
  logs_destination           = "log-analytics"
  log_analytics_workspace_id = azurerm_log_analytics_workspace.main.id
  infrastructure_subnet_id   = azurerm_subnet.apps.id
  workload_profile {
    name                  = "Consumption"
    workload_profile_type = "Consumption"
  }
  tags = local.tags
  lifecycle {
    ignore_changes = [infrastructure_resource_group_name]
  }
}

resource "azurerm_container_app" "portal" {
  name                         = "${var.name}-portal"
  resource_group_name          = azurerm_resource_group.main.name
  container_app_environment_id = azurerm_container_app_environment.main.id
  revision_mode                = "Single"
  workload_profile_name        = "Consumption"
  tags                         = local.tags

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.app.id]
  }
  registry {
    server   = azurerm_container_registry.main.login_server
    identity = azurerm_user_assigned_identity.app.id
  }
  secret {
    name  = "db-pass"
    value = random_password.db.result
  }
  secret {
    name  = "kiosk-key"
    value = random_password.kiosk.result
  }
  secret {
    name  = "signing-key"
    value = base64encode(tls_private_key.signing.private_key_pem_pkcs8)
  }
  ingress {
    external_enabled = true
    target_port      = 8080
    traffic_weight {
      latest_revision = true
      percentage      = 100
    }
  }
  template {
    min_replicas = 2
    max_replicas = 3
    container {
      name   = "portal"
      image  = "${azurerm_container_registry.main.login_server}/citizen-portal:${var.image_tag}"
      cpu    = 0.25
      memory = "0.5Gi"
      env {
        name  = "CLOUD_NAME"
        value = "Azure ${var.location}"
      }
      env {
        name  = "DB_HOST"
        value = azurerm_postgresql_flexible_server.main.fqdn
      }
      env {
        name  = "DB_USER"
        value = "citizenadmin"
      }
      env {
        name  = "DB_NAME"
        value = azurerm_postgresql_flexible_server_database.main.name
      }
      env {
        name        = "DB_PASS"
        secret_name = "db-pass"
      }
      env {
        name        = "KIOSK_KEY"
        secret_name = "kiosk-key"
      }
      env {
        name        = "SIGNING_KEY_B64"
        secret_name = "signing-key"
      }
      readiness_probe {
        transport = "HTTP"
        port      = 8080
        path      = "/health"
      }
    }
  }
  depends_on = [time_sleep.role]
}

output "url" {
  value = "https://${azurerm_container_app.portal.ingress[0].fqdn}"
}
output "registry_name" {
  value = azurerm_container_registry.main.name
}
output "registry" {
  value = "${azurerm_container_registry.main.login_server}/citizen-portal"
}
