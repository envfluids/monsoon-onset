# -----------------------------------------------------------------------------
# Storage Module
# Creates GCS buckets, Artifact Registry, and lifecycle policies
#
# Buckets:
#   common: shared weights, ICs, full-field model outputs, intermediate markers
#   region (one per region): post-processed and blended region-specific outputs
# -----------------------------------------------------------------------------

# -----------------------------------------------------------------------------
# Common Bucket
# gs://${name_prefix}-${env}-common-${project_id}/
#   weights/    — model checkpoints, sparse matrices, blend supports, mask files
#   ic/         — initial conditions shared across regions
#   full_field/ — raw model outputs shared across regions
#   intermediate/ — markers, latest-date files, per-(model,region) done flags
# -----------------------------------------------------------------------------

resource "google_storage_bucket" "common" {
  name     = "${var.name_prefix}-${var.environment}-common-${var.project_id}"
  project  = var.project_id
  location = var.region

  force_destroy = var.bucket_force_destroy

  uniform_bucket_level_access = true

  versioning {
    enabled = var.enable_versioning
  }

  # Deleted and overwritten objects stay restorable for this long.
  soft_delete_policy {
    retention_duration_seconds = var.soft_delete_retention_days * 86400
  }

  # Holds the operational weights, ICs and full-field outputs: a plan that
  # would delete or replace this bucket fails instead.
  lifecycle {
    prevent_destroy = true
  }

  # Archive full-field raw forecasts to NEARLINE after archive_after_days
  dynamic "lifecycle_rule" {
    for_each = var.archive_after_days != null ? [1] : []
    content {
      condition {
        age                   = var.archive_after_days
        matches_storage_class = ["STANDARD"]
        matches_prefix        = ["full_field/"]
      }
      action {
        type          = "SetStorageClass"
        storage_class = "NEARLINE"
      }
    }
  }

  # Delete ic/, intermediate/, and JAX compilation cache objects after retention_days
  lifecycle_rule {
    condition {
      age            = var.retention_days
      matches_prefix = ["ic/", "intermediate/", "jax-cache/"]
    }
    action {
      type = "Delete"
    }
  }

  cors {
    origin          = ["*"]
    method          = ["GET", "HEAD"]
    response_header = ["Content-Type"]
    max_age_seconds = 3600
  }

  labels = {
    environment = var.environment
    managed_by  = "terraform"
    purpose     = "common"
  }
}

# -----------------------------------------------------------------------------
# Per-Region Buckets
# gs://${name_prefix}-${env}-region-${region}-${project_id}/
#   output/  — post-processed and blended outputs for this region
#   latest.txt — last successfully synced date
# -----------------------------------------------------------------------------

resource "google_storage_bucket" "region" {
  for_each = var.regions

  name     = "${var.name_prefix}-${var.environment}-${each.key}-${var.project_id}"
  project  = var.project_id
  location = var.region

  force_destroy = var.bucket_force_destroy

  uniform_bucket_level_access = true

  versioning {
    enabled = var.enable_versioning
  }

  soft_delete_policy {
    retention_duration_seconds = var.soft_delete_retention_days * 86400
  }

  # Holds the delivered regional outputs (DryWetCast, the India store).
  lifecycle {
    prevent_destroy = true
  }

  dynamic "lifecycle_rule" {
    for_each = var.archive_after_days != null ? [1] : []
    content {
      condition {
        age                   = var.archive_after_days
        matches_storage_class = ["STANDARD"]
        matches_prefix        = ["output/"]
      }
      action {
        type          = "SetStorageClass"
        storage_class = "NEARLINE"
      }
    }
  }

  cors {
    origin          = ["*"]
    method          = ["GET", "HEAD"]
    response_header = ["Content-Type"]
    max_age_seconds = 3600
  }

  labels = {
    environment     = var.environment
    managed_by      = "terraform"
    forecast_region = each.key
  }
}

# -----------------------------------------------------------------------------
# Folder markers (placeholder objects to keep top-level prefixes visible)
# -----------------------------------------------------------------------------

resource "google_storage_bucket_object" "common_folders" {
  for_each = toset([
    "weights/.keep",
    "ic/.keep",
    "full_field/.keep",
    "intermediate/.keep",
    "jax-cache/.keep",
  ])

  bucket  = google_storage_bucket.common.name
  name    = each.key
  content = "# Placeholder for folder structure"
}

resource "google_storage_bucket_object" "region_folders" {
  for_each = google_storage_bucket.region

  bucket  = each.value.name
  name    = "output/.keep"
  content = "# Placeholder for folder structure"
}

# -----------------------------------------------------------------------------
# Artifact Registry for Container Images
# -----------------------------------------------------------------------------

resource "google_artifact_registry_repository" "containers" {
  project       = var.project_id
  location      = var.region
  repository_id = "${var.name_prefix}-${var.environment}-containers"
  format        = "DOCKER"

  labels = {
    environment = var.environment
    managed_by  = "terraform"
  }

  dynamic "cleanup_policies" {
    for_each = var.environment == "dev" ? [1] : []
    content {
      id     = "keep-most-recent-versions"
      action = "KEEP"
      most_recent_versions {
        keep_count = 3
      }
    }
  }

  # Images tagged with a DryWetCast role (products/drywetcast/pins.yaml) are
  # never deleted, so the fallback version survives any number of rebuilds.
  # KEEP takes precedence over DELETE.
  dynamic "cleanup_policies" {
    for_each = var.environment == "dev" ? [1] : []
    content {
      id     = "keep-role-tagged-images"
      action = "KEEP"
      condition {
        tag_state    = "TAGGED"
        tag_prefixes = ["live", "fallback", "candidate"]
      }
    }
  }

  dynamic "cleanup_policies" {
    for_each = var.environment == "dev" ? [1] : []
    content {
      id     = "delete-old-images-after-retention"
      action = "DELETE"
      condition {
        older_than = var.artifact_registry_cleanup_older_than
      }
    }
  }
}

# -----------------------------------------------------------------------------
# IAM Bindings
# -----------------------------------------------------------------------------

resource "google_service_account" "pipeline" {
  project      = var.project_id
  account_id   = "${var.name_prefix}-${var.environment}-pipeline"
  display_name = "Monsoon Pipeline Service Account (${var.environment})"
}

# Pipeline SA can read/write common bucket (ICs, weights, full-field, intermediate)
resource "google_storage_bucket_iam_member" "pipeline_common_bucket" {
  bucket = google_storage_bucket.common.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.pipeline.email}"
}

# Operators who can add, replace and delete objects in the common bucket, e.g.
# to replace a bad input file by hand (20261201T00's 18z GRIB). Overwriting an
# object needs storage.objects.delete, which create-only access lacks.
resource "google_storage_bucket_iam_member" "common_bucket_object_admins" {
  for_each = toset(var.common_bucket_object_admins)

  bucket = google_storage_bucket.common.name
  role   = "roles/storage.objectAdmin"
  member = each.value
}

# Pipeline SA can read/write each region bucket (post-processed outputs, blend, sync)
resource "google_storage_bucket_iam_member" "pipeline_region_buckets" {
  for_each = google_storage_bucket.region

  bucket = each.value.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.pipeline.email}"
}

resource "google_artifact_registry_repository_iam_member" "pipeline_ar" {
  project    = var.project_id
  location   = var.region
  repository = google_artifact_registry_repository.containers.name
  role       = "roles/artifactregistry.reader"
  member     = "serviceAccount:${google_service_account.pipeline.email}"
}

resource "google_project_iam_member" "pipeline_batch_agent_reporter" {
  project = var.project_id
  role    = "roles/batch.agentReporter"
  member  = "serviceAccount:${google_service_account.pipeline.email}"
}

# pipeline-state reads Batch job states for the ensemble fallback ladder.
resource "google_project_iam_member" "pipeline_batch_job_viewer" {
  count = var.grant_pipeline_batch_job_viewer ? 1 : 0

  project = var.project_id
  role    = "roles/batch.jobsViewer"
  member  = "serviceAccount:${google_service_account.pipeline.email}"
}

resource "google_project_iam_member" "pipeline_logging" {
  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = "serviceAccount:${google_service_account.pipeline.email}"
}

# -----------------------------------------------------------------------------
# External Share Bucket (optional; created only when readers are configured)
# gs://${name_prefix}-${env}-share-${project_id}/
#   Read-only data for external collaborators, e.g. regional subsets of the
#   AIFS reforecasts and IMERG. Each reader gets its own service account with
#   objectViewer on this bucket only, limited by an IAM condition to objects
#   under <key>/ (e.g. ajaya/, dave/), so readers cannot see each other's data.
#   Keys are created outside Terraform so private keys never enter state.
# -----------------------------------------------------------------------------

locals {
  external_share_enabled = length(var.external_share_readers) > 0
}

resource "google_storage_bucket" "share" {
  count = local.external_share_enabled ? 1 : 0

  name     = "${var.name_prefix}-${var.environment}-share-${var.project_id}"
  project  = var.project_id
  location = var.region

  force_destroy = var.environment == "dev"

  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"

  labels = {
    environment = var.environment
    managed_by  = "terraform"
    purpose     = "external-share"
  }
}

resource "google_service_account" "share_reader" {
  for_each = var.external_share_readers

  project      = var.project_id
  account_id   = "ext-${each.key}-reader"
  display_name = each.value
}

# Each external reader can read objects under its own <key>/ prefix, and list
# only with that prefix (e.g. gcloud storage ls gs://<bucket>/<key>/). Listing
# the bucket root or another reader's prefix is denied. The bucket uses
# uniform bucket-level access, so these conditions are the only object ACLs.
resource "google_storage_bucket_iam_member" "share_readers" {
  for_each = google_service_account.share_reader

  bucket = google_storage_bucket.share[0].name
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${each.value.email}"

  condition {
    title       = "only-${each.key}-prefix"
    description = "Read and list objects under ${each.key}/ only"
    expression = join(" || ", [
      "resource.name.startsWith(\"projects/_/buckets/${google_storage_bucket.share[0].name}/objects/${each.key}/\")",
      "(resource.type == \"storage.googleapis.com/Bucket\" && api.getAttribute(\"storage.googleapis.com/objectListPrefix\", \"\").startsWith(\"${each.key}/\"))",
    ])
  }
}

# Uploaders can add, replace and delete objects in the share bucket only
resource "google_storage_bucket_iam_member" "share_uploaders" {
  for_each = local.external_share_enabled ? toset(var.external_share_uploaders) : toset([])

  bucket = google_storage_bucket.share[0].name
  role   = "roles/storage.objectAdmin"
  member = each.value
}

# Uploaders can mint short-lived credentials as each reader service account,
# for `gcloud storage sign-url --impersonate-service-account=ext-<key>-reader@...`
# (signed download URLs valid up to 12 hours, no service account keys needed).
# Granted on the reader service accounts only, nothing project-wide.
resource "google_service_account_iam_member" "share_uploaders_token_creator" {
  for_each = {
    for pair in setproduct(keys(google_service_account.share_reader), var.external_share_uploaders) :
    "${pair[0]}/${pair[1]}" => { reader = pair[0], member = pair[1] }
  }

  service_account_id = google_service_account.share_reader[each.value.reader].name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = each.value.member
}
