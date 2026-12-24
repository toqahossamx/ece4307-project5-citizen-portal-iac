terraform {
  required_version = ">= 1.10"
  required_providers {
    google = { source = "hashicorp/google", version = "~> 7.0" }
    random = { source = "hashicorp/random", version = "~> 3.6" }
    tls    = { source = "hashicorp/tls", version = "~> 4.0" }
  }
  backend "s3" {}
}

variable "project_id" {
  type = string
}
variable "region" {
  type    = string
  default = "europe-west1"
}
variable "image_tag" {
  type = string
}
variable "name" {
  type    = string
  default = "p5iac"
}

provider "google" {
  project        = var.project_id
  region         = var.region
  default_labels = { project = "p5-citizen-portal-iac", owner = "p5-team", environment = "lab" }
}

resource "random_id" "suffix" { # a deleted Cloud SQL name cannot be reused for a week
  byte_length = 3
}
resource "random_password" "db" {
  length  = 32
  special = false
}
resource "random_password" "kiosk" {
  length  = 48
  special = false
}
resource "tls_private_key" "signing" {
  algorithm = "ED25519"
}

resource "google_artifact_registry_repository" "main" {
  repository_id = var.name
  location      = var.region
  format        = "DOCKER"
}

# ---------- PostgreSQL: no authorised networks, reachable only through the IAM-checked connector ----------
resource "google_sql_database_instance" "main" {
  name                = "${var.name}-db-${random_id.suffix.hex}"
  region              = var.region
  database_version    = "POSTGRES_16"
  deletion_protection = false
  settings {
    tier      = "db-f1-micro"
    edition   = "ENTERPRISE"
    disk_size = 10
    ip_configuration {
      ipv4_enabled = true
      ssl_mode     = "ENCRYPTED_ONLY"
    }
  }
}

resource "google_sql_database" "main" {
  name            = "citizen_portal"
  instance        = google_sql_database_instance.main.name
  deletion_policy = "ABANDON"
}

resource "google_sql_user" "main" {
  name            = "citizenadmin"
  instance        = google_sql_database_instance.main.name
  password        = random_password.db.result
  deletion_policy = "ABANDON"
}

# ---------- Identity and secrets ----------
resource "google_service_account" "app" {
  account_id   = "${var.name}-app"
  display_name = "Citizen portal runtime"
}

resource "google_project_iam_member" "sql" {
  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = google_service_account.app.member
}

locals {
  secret_names = toset(["DB_PASS", "KIOSK_KEY", "SIGNING_KEY_B64"])
  secret_values = {
    DB_PASS         = random_password.db.result
    KIOSK_KEY       = random_password.kiosk.result
    SIGNING_KEY_B64 = base64encode(tls_private_key.signing.private_key_pem_pkcs8)
  }
}

resource "google_secret_manager_secret" "app" {
  for_each  = local.secret_names
  secret_id = "${var.name}-${lower(replace(each.key, "_", "-"))}"
  replication {
    auto {}
  }
}

resource "google_secret_manager_secret_version" "app" {
  for_each    = local.secret_names
  secret      = google_secret_manager_secret.app[each.key].id
  secret_data = local.secret_values[each.key]
}

resource "google_secret_manager_secret_iam_member" "app" {
  for_each  = local.secret_names
  secret_id = google_secret_manager_secret.app[each.key].id
  role      = "roles/secretmanager.secretAccessor"
  member    = google_service_account.app.member
}

# ---------- App: Cloud Run ----------
resource "google_cloud_run_v2_service" "portal" {
  name                = "${var.name}-portal"
  location            = var.region
  ingress             = "INGRESS_TRAFFIC_ALL"
  deletion_protection = false
  template {
    service_account       = google_service_account.app.email
    execution_environment = "EXECUTION_ENVIRONMENT_GEN2"
    scaling {
      min_instance_count = 1
      max_instance_count = 3
    }
    volumes {
      name = "cloudsql"
      cloud_sql_instance {
        instances = [google_sql_database_instance.main.connection_name]
      }
    }
    containers {
      image = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.main.repository_id}/citizen-portal:${var.image_tag}"
      ports {
        container_port = 8080
      }
      resources {
        limits = { cpu = "1", memory = "512Mi" }
      }
      dynamic "env" {
        for_each = {
          CLOUD_NAME = "GCP ${var.region}"
          DB_HOST    = "/cloudsql/${google_sql_database_instance.main.connection_name}"
          DB_USER    = google_sql_user.main.name
          DB_NAME    = google_sql_database.main.name
          DB_SSLMODE = "disable" # local socket; the connector encrypts the traffic to Cloud SQL
        }
        content {
          name  = env.key
          value = env.value
        }
      }
      dynamic "env" {
        for_each = local.secret_names
        content {
          name = env.value
          value_source {
            secret_key_ref {
              secret  = google_secret_manager_secret.app[env.value].secret_id
              version = "latest"
            }
          }
        }
      }
      volume_mounts {
        name       = "cloudsql"
        mount_path = "/cloudsql"
      }
      startup_probe {
        period_seconds    = 10
        timeout_seconds   = 5
        failure_threshold = 12
        http_get {
          path = "/health"
        }
      }
    }
  }
  depends_on = [google_secret_manager_secret_version.app, google_secret_manager_secret_iam_member.app, google_project_iam_member.sql]
}

resource "google_cloud_run_v2_service_iam_member" "public" {
  name     = google_cloud_run_v2_service.portal.name
  location = var.region
  role     = "roles/run.invoker"
  member   = "allUsers"
}

output "url" {
  value = google_cloud_run_v2_service.portal.uri
}
output "registry" {
  value = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.main.repository_id}/citizen-portal"
}
