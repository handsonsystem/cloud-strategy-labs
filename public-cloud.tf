# main.tf

# Configure the Google Cloud provider
provider "google" {
  project = var.gcp_project_id
  region  = var.gcp_region
}

# Enable necessary Google Cloud APIs
resource "google_project_service" "apis" {
  for_each = toset([
    "run.googleapis.com",
    "sqladmin.googleapis.com",
    "secretmanager.googleapis.com",
    "compute.googleapis.com",
    "iam.googleapis.com",
    "storage.googleapis.com",
    "cloudresourcemanager.googleapis.com",
  ])
  service                    = each.key
  disable_dependent_services = true
}

# Create a VPC network
resource "google_compute_network" "vpc_network" {
  name                    = "api-vpc-network"
  auto_create_subnetworks = false
}

# Create a subnet
resource "google_compute_subnetwork" "subnet" {
  name          = "api-subnet"
  ip_cidr_range = "10.0.0.0/24"
  network       = google_compute_network.vpc_network.id
}

# Create a regional Cloud SQL for PostgreSQL instance
resource "google_sql_database_instance" "postgres_instance" {
  name             = "api-postgres-instance"
  database_version = "POSTGRES_13"
  region           = var.gcp_region
  settings {
    tier              = "db-g1-small"
    availability_type = "REGIONAL"
    ip_configuration {
      ipv4_enabled    = false
      private_network = google_compute_network.vpc_network.id
    }
  }
  deletion_protection = false
}

# Create a database in the Cloud SQL instance
resource "google_sql_database" "database" {
  name     = "api_database"
  instance = google_sql_database_instance.postgres_instance.name
}

# Create a user for the Cloud SQL instance
resource "google_sql_user" "user" {
  name     = "api_user"
  instance = google_sql_database_instance.postgres_instance.name
  password = random_password.password.result
}

# Generate a random password for the database user
resource "random_password" "password" {
  length  = 16
  special = true
}

# Create a secret in Secret Manager for the database password
resource "google_secret_manager_secret" "db_password_secret" {
  secret_id = "db-password"
  replication {
    automatic = true
  }
}

# Create a secret version with the database password
resource "google_secret_manager_secret_version" "db_password_secret_version" {
  secret      = google_secret_manager_secret.db_password_secret.id
  secret_data = random_password.password.result
}

# Create a Cloud Run service
resource "google_cloud_run_v2_service" "api_service" {
  name     = "api-service"
  location = var.gcp_region
  template {
    containers {
      image = "gcr.io/cloudrun/hello" # Replace with your container image
      env {
        name  = "DB_PASSWORD"
        value_source {
          secret_key_ref {
            secret  = google_secret_manager_secret.db_password_secret.secret_id
            version = "latest"
          }
        }
      }
    }
    vpc_access {
      connector = google_vpc_access_connector.connector.id
      egress    = "ALL_TRAFFIC"
    }
  }
  traffic {
    percent         = 100
    type            = "TRAFFIC_TARGET_ALLOCATION_TYPE_LATEST"
  }
}

# Create a Serverless VPC Access connector
resource "google_vpc_access_connector" "connector" {
  name          = "api-connector"
  ip_cidr_range = "10.8.0.0/28"
  network       = google_compute_network.vpc_network.name
}

# Allow unauthenticated access to the Cloud Run service
resource "google_cloud_run_service_iam_member" "noauth" {
  location = google_cloud_run_v2_service.api_service.location
  service  = google_cloud_run_v2_service.api_service.name
  role     = "roles/run.invoker"
  member   = "allUsers"
}

# Create a Cloud Storage bucket for the static site
resource "google_storage_bucket" "static_site_bucket" {
  name          = "${var.gcp_project_id}-static-site"
  location      = "US"
  force_destroy = true
  website {
    main_page_suffix = "index.html"
    not_found_page   = "404.html"
  }
}

# Make the bucket publicly readable
resource "google_storage_bucket_iam_member" "public_rule" {
  bucket = google_storage_bucket.static_site_bucket.name
  role   = "roles/storage.objectViewer"
  member = "allUsers"
}

# Create a global IP address for the load balancer
resource "google_compute_global_address" "ip_address" {
  name = "cdn-ip"
}

# Create a backend bucket for the CDN
resource "google_compute_backend_bucket" "backend_bucket" {
  name        = "static-site-backend-bucket"
  bucket_name = google_storage_bucket.static_site_bucket.name
  enable_cdn  = true
}

# Create a URL map for the load balancer
resource "google_compute_url_map" "url_map" {
  name            = "cdn-url-map"
  default_service = google_compute_backend_bucket.backend_bucket.id
}

# Create a target HTTP proxy for the load balancer
resource "google_compute_target_http_proxy" "target_proxy" {
  name    = "cdn-target-proxy"
  url_map = google_compute_url_map.url_map.id
}

# Create a global forwarding rule for the load balancer
resource "google_compute_global_forwarding_rule" "forwarding_rule" {
  name       = "cdn-forwarding-rule"
  target     = google_compute_target_http_proxy.target_proxy.id
  port_range = "80"
  ip_address = google_compute_global_address.ip_address.id
}
