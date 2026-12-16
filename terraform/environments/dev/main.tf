# Rerun apply after granting compute.securityAdmin to the tf-apply service account.
# -----------------------------------------------------------------------------
# Development Environment
# -----------------------------------------------------------------------------

terraform {
  backend "gcs" {
    # Configure via: terraform init -backend-config="bucket=<your-tf-state-bucket>"
    prefix = "monsoon/dev"
  }

  # Exact pin: the version CI plans and applies have used (8.12.0 since at least Dec 9).
  # To bump: change both versions here, run `tofu providers lock -platform=linux_amd64
  # -platform=darwin_arm64` in this directory, and commit .terraform.lock.hcl.
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "8.12.0"
    }
    google-beta = {
      source  = "hashicorp/google-beta"
      version = "8.12.0"
    }
  }
}

# Reconciles the ecmwf-api-url secret version that exists in GCP but was
# missing from state. No-op after the first successful apply imports it.
import {
  to = module.compute.google_secret_manager_secret_version.external_api["ECMWF_API_URL"]
  id = "projects/${var.project_id}/secrets/ecmwf-api-url/versions/1"
}

provider "google" {
  project = var.project_id
  region  = var.region
}

provider "google-beta" {
  project = var.project_id
  region  = var.region
}

# -----------------------------------------------------------------------------
# Variables
# -----------------------------------------------------------------------------

variable "project_id" {
  description = "GCP project ID"
  type        = string
}

variable "region" {
  description = "GCP region"
  type        = string
  default     = "us-central1"
}

variable "external_api_secrets" {
  description = "Map of env-var name → secret value for external APIs (e.g., ECMWF MARS). Pass via TF_VAR_external_api_secrets or a gitignored *.tfvars file."
  type        = map(string)
  default     = {}
  sensitive   = true
}

variable "google_drive_credentials_json" {
  description = "Google Drive OAuth credentials JSON for the sync job. Prefer passing from sync/.auth/credentials.json via a gitignored tfvars file."
  type        = string
  default     = ""
  sensitive   = true
}

variable "google_drive_token_json" {
  description = "Google Drive OAuth token JSON for the sync job. Prefer passing from sync/.auth/token.json via a gitignored tfvars file."
  type        = string
  default     = ""
  sensitive   = true
}

variable "gencast_tpu_zone" {
  description = "Zone for GenCast TPU v5p jobs. Defaults to us-central1-a; set to us-east5-a if TPU capacity is moved east."
  type        = string
  default     = "us-central1-a"

  validation {
    condition     = contains(["us-central1-a", "us-east5-a"], var.gencast_tpu_zone)
    error_message = "GenCast TPU v5p jobs should use us-central1-a or us-east5-a."
  }
}

variable "gencast_tpu_subnet_cidr" {
  description = "CIDR for the optional GenCast TPU subnet when gencast_tpu_zone is outside the primary region"
  type        = string
  default     = "10.16.0.0/20"
}

variable "disabled_models" {
  description = "Versioned model names to disable globally in this environment. Hyphen and underscore spellings are both accepted, for example AIFS-ENS-v2 or AIFS_ENS_v2."
  type        = set(string)
  default     = ["gencast", "AIFS_single_v2", "neuralgcm"]

  validation {
    condition = alltrue([
      for model in var.disabled_models :
      contains(["AIFS_single_v2", "AIFS_ENS_v2", "neuralgcm", "gencast"], replace(model, "-", "_"))
    ])
    error_message = "disabled_models entries must be one of AIFS_single_v2, AIFS_ENS_v2, neuralgcm, gencast (case-sensitive)."
  }
}

variable "disabled_region_models" {
  description = "Per-region models to switch off without removing them from the region definition, for seasonal on/off control. Map of region → versioned model names; hyphen and underscore spellings are both accepted."
  type        = map(set(string))
  default = {
    ethiopia = ["AIFS_ENS_v2"]
  }

  validation {
    condition = alltrue([
      for region, models in var.disabled_region_models :
      contains(["india", "ethiopia"], region) && alltrue([
        for model in models :
        contains(["AIFS_single_v2", "AIFS_ENS_v2", "neuralgcm", "gencast"], replace(model, "-", "_"))
      ])
    ])
    error_message = "disabled_region_models keys must be india or ethiopia, and models must be one of AIFS_single_v2, AIFS_ENS_v2, neuralgcm, gencast (case-sensitive)."
  }
}

variable "disabled_stages" {
  description = "Per-region stages to switch off without removing them from the region definition, for seasonal on/off control. Map of region → stages (blend, model_diagnostics, drywetcast, sync)."
  type        = map(set(string))
  default = {
    india    = ["model_diagnostics"]
    ethiopia = ["blend", "model_diagnostics"]
  }

  validation {
    condition = alltrue([
      for region, stages in var.disabled_stages :
      contains(["india", "ethiopia"], region) && alltrue([
        for stage in stages : contains(["blend", "model_diagnostics", "drywetcast", "sync"], stage)
      ])
    ])
    error_message = "disabled_stages keys must be india or ethiopia, and stages must be blend, model_diagnostics, drywetcast or sync."
  }
}

variable "drywetcast_ncmrwf_cutoff_utc" {
  description = "UTC time (HH:MM) on the forecast date after which a pass makes one last NCMRWF check and marks missing NCMRWF DryWetCast products unavailable. Needs a scheduled pass at or after it."
  type        = string
  default     = "14:00"

  validation {
    condition     = can(regex("^([01][0-9]|2[0-3]):[0-5][0-9]$", var.drywetcast_ncmrwf_cutoff_utc))
    error_message = "drywetcast_ncmrwf_cutoff_utc must be HH:MM (UTC)."
  }
}

variable "india_ensemble_deadline_utc" {
  description = "UTC time (HH:MM) by which today's India AIFS ensemble done marker should exist; a check at this time logs DELIVERY_LATE (alerted) if it doesn't."
  type        = string
  # The ensemble marker normally lands ~08:05 (2 GPUs; Oct 14: 08:04:46) and the
  # GEFS products ~4-6 min later, so a check at 08:25 still leaves a few minutes'
  # warning before the 14:00 IST (08:30 UTC) target.
  default = "08:25"

  validation {
    condition     = can(regex("^([01][0-9]|2[0-3]):[0-5][0-9]$", var.india_ensemble_deadline_utc))
    error_message = "india_ensemble_deadline_utc must be HH:MM (UTC)."
  }
}

variable "india_gefs_products_deadline_utc" {
  description = "UTC time (HH:MM) by which today's GEFS DryWetCast products should be done and synced to Drive; a check at this time logs DELIVERY_LATE (alerted) for any that aren't."
  type        = string
  # The partner's target: 14:00 IST.
  default = "08:30"

  validation {
    condition     = can(regex("^([01][0-9]|2[0-3]):[0-5][0-9]$", var.india_gefs_products_deadline_utc))
    error_message = "india_gefs_products_deadline_utc must be HH:MM (UTC)."
  }
}

variable "india_ncmrwf_products_deadline_utc" {
  description = "UTC time (HH:MM) by which today's NCMRWF DryWetCast products should be done and synced, or marked unavailable; a check at this time logs DELIVERY_LATE (alerted) for any still pending."
  type        = string
  # After the 14:00 NCMRWF cutoff pass (drywetcast_ncmrwf_cutoff_utc) and its sync.
  default = "14:30"

  validation {
    condition     = can(regex("^([01][0-9]|2[0-3]):[0-5][0-9]$", var.india_ncmrwf_products_deadline_utc))
    error_message = "india_ncmrwf_products_deadline_utc must be HH:MM (UTC)."
  }
}

variable "ensemble_fallback_region" {
  description = "Region for the ensemble ladder's fb1 step (a2-highgpu-2g). Each candidate has one A100 zone and a 16-GPU quota (Oct 14, 2026)."
  type        = string
  default     = "us-east1"

  validation {
    condition     = contains(["us-east1", "us-west1", "us-west3", "us-west4"], var.ensemble_fallback_region)
    error_message = "ensemble_fallback_region must be us-east1, us-west1, us-west3 or us-west4 (A100 regions other than us-central1)."
  }
}

variable "ensemble_fallback_subnet_cidr" {
  description = "CIDR for the ensemble fallback subnet in ensemble_fallback_region"
  type        = string
  default     = "10.32.0.0/20"
}

variable "ensemble_ladder_force" {
  description = "Tests only: submit this fallback step as soon as the ensemble's primary job exists and give it the date (\"\" = normal ladder). Every forced run needs approval; see the ladder test plan."
  type        = string
  default     = ""

  validation {
    condition     = contains(["", "fb1", "fb2"], var.ensemble_ladder_force)
    error_message = "ensemble_ladder_force must be \"\", fb1 or fb2."
  }
}

variable "ensemble_ladder_after_minutes" {
  description = "Minutes the primary job may wait without starting before every fallback step is queued. 10 normally (a normal start takes ~6-6.5 min); 1 only for the race test."
  type        = number
  default     = 10

  validation {
    condition     = var.ensemble_ladder_after_minutes >= 1 && floor(var.ensemble_ladder_after_minutes) == var.ensemble_ladder_after_minutes
    error_message = "ensemble_ladder_after_minutes must be a whole number >= 1."
  }
}

variable "ensemble_max_attempts" {
  description = "Batch attempts per date for the AIFS_ENS_v2 job before a FAILED/CANCELLED job stops being resubmitted."
  type        = number
  default     = 3
}

variable "drywetcast_drive_sync" {
  description = "Mirror each finished DryWetCast config to the Drive folder (adds the india drywetcast sync rule). Turn on only after the sync job's ACTION=probe passes."
  type        = bool
  # On since the probe passed (Oct 13, 2026): token valid, folder writable.
  # Set false to stop Drive delivery; the bucket outputs don't depend on it.
  default = true
}

variable "scheduler_paused" {
  description = "Pause the pipeline Cloud Scheduler job. Workflow runs can still be started manually."
  type        = bool
  default     = false
}

locals {
  environment        = "dev"
  gencast_tpu_region = regex("^(.+)-[a-z]$", var.gencast_tpu_zone)[0]

  # Delivery checks: a scheduler job per check (UTC time -> cron) runs the
  # workflow's check_delivery, which asks pipeline-state's /delivery and logs
  # DELIVERY_LATE for anything missing. items are what pipeline-state checks.
  delivery_checks = {
    ensemble = {
      time  = var.india_ensemble_deadline_utc
      items = [{ marker = "intermediate/AIFS_ENS_v2_india_%DATE%_done" }]
    }
    gefs_products = {
      time = var.india_gefs_products_deadline_utc
      items = [
        for config in ["gefs_reduced", "gefs_full"] :
        { drywetcast = config, region = "india", synced = var.drywetcast_drive_sync }
      ]
    }
    ncmrwf_products = {
      time = var.india_ncmrwf_products_deadline_utc
      items = [
        for config in ["ncmrwf_reduced", "ncmrwf_full"] :
        { drywetcast = config, region = "india", synced = var.drywetcast_drive_sync }
      ]
    }
  }
  disabled_model_ids = toset([for model in var.disabled_models : replace(model, "-", "_")])
  drive_api_secrets = {
    for name, value in {
      GOOGLE_DRIVE_CREDENTIALS_JSON = var.google_drive_credentials_json
      GOOGLE_DRIVE_TOKEN_JSON       = var.google_drive_token_json
    } : name => value
    if value != ""
  }
  external_api_secrets = merge(var.external_api_secrets, local.drive_api_secrets)
  model_sync_rule_exclusions = {
    AIFS_single_v2 = {
      india    = ["AIFS_single_v2"]
      ethiopia = ["AIFS_single_v2"]
    }
    AIFS_ENS_v2 = {
      ethiopia = ["AIFS_ENS_v2"]
    }
    neuralgcm = {
      india    = ["NeuralGCM"]
      ethiopia = ["NeuralGCM"]
    }
    gencast = {
      ethiopia = ["GenCast"]
    }
  }
  model_stage_exclusions = {}
  additional_subnets = merge(
    local.gencast_tpu_region == var.region ? {} : {
      gencast-tpu = {
        region = local.gencast_tpu_region
        cidr   = var.gencast_tpu_subnet_cidr
      }
    },
    {
      # The ensemble ladder's fb1 Batch VMs (no external IPs): the module gives
      # the subnet Private Google Access, plus a Cloud Router and Cloud NAT.
      ens-fallback = {
        region = var.ensemble_fallback_region
        cidr   = var.ensemble_fallback_subnet_cidr
      }
    },
  )

  base_regions = {
    india = {
      models = ["AIFS_single_v2", "AIFS_ENS_v2", "neuralgcm"]
      stages = ["model_diagnostics", "drywetcast", "sync"]
      sync = {
        rules = concat(
          ["AIFS_single_v2", "NeuralGCM", "model_diagnostics"],
          var.drywetcast_drive_sync ? ["drywetcast"] : [],
        )
        # No operational repo is wired up in the cloud; keep it off so a future
        # push implementation can't start pushing from dev.
        git_push  = false
        date_kind = "date"
      }
    }
    ethiopia = {
      models = ["AIFS_single_v2", "AIFS_ENS_v2", "neuralgcm", "gencast"]
      stages = ["blend", "model_diagnostics", "sync"]
      sync = {
        rules     = ["AIFS_single_v2", "AIFS_ENS_v2", "NeuralGCM", "GenCast", "blend", "model_diagnostics"]
        git_push  = false
        date_kind = "aifs_date"
      }
    }
  }

  # Models off in each region: disabled everywhere, or only in that region.
  disabled_model_ids_by_region = {
    for region_name in keys(local.base_regions) :
    region_name => setunion(
      local.disabled_model_ids,
      [for model in try(var.disabled_region_models[region_name], toset([])) : replace(model, "-", "_")],
    )
  }

  disabled_stages_by_region = {
    for region_name in keys(local.base_regions) :
    region_name => toset(flatten([
      [
        for model in local.disabled_model_ids_by_region[region_name] :
        lookup(lookup(local.model_stage_exclusions, model, {}), region_name, [])
      ],
      tolist(try(var.disabled_stages[region_name], toset([]))),
    ]))
  }

  # Disabling the blend or model_diagnostics stage also drops its same-named sync rule.
  disabled_sync_rules_by_region = {
    for region_name in keys(local.base_regions) :
    region_name => toset(flatten([
      [
        for model in local.disabled_model_ids_by_region[region_name] :
        lookup(lookup(local.model_sync_rule_exclusions, model, {}), region_name, [])
      ],
      tolist(try(var.disabled_stages[region_name], toset([]))),
    ]))
  }

  regions = {
    for region_name, cfg in local.base_regions :
    region_name => {
      models = [
        for model in cfg.models : model
        if !contains(local.disabled_model_ids_by_region[region_name], model)
      ]
      stages = [
        for stage in cfg.stages : stage
        if !contains(local.disabled_stages_by_region[region_name], stage)
      ]
      sync = {
        rules = [
          for rule in cfg.sync.rules : rule
          if !contains(local.disabled_sync_rules_by_region[region_name], rule)
        ]
        git_push  = cfg.sync.git_push
        date_kind = cfg.sync.date_kind
      }
    }
  }
}

# -----------------------------------------------------------------------------
# Networking
# -----------------------------------------------------------------------------

module "networking" {
  source = "../../modules/networking"

  project_id  = var.project_id
  region      = var.region
  environment = local.environment

  additional_subnets = local.additional_subnets
}

# -----------------------------------------------------------------------------
# Storage
# -----------------------------------------------------------------------------

module "storage" {
  source = "../../modules/storage"

  project_id  = var.project_id
  region      = var.region
  environment = local.environment
  regions     = local.regions

  # Dev: shorter retention, no archival
  retention_days     = 30
  enable_versioning  = false
  archive_after_days = null

  # Dev runs the operational India pilot, so its buckets get the same
  # protection as prod: no force_destroy, and deleted or overwritten objects
  # are restorable for 7 days (soft delete covers what versioning would).
  bucket_force_destroy       = false
  soft_delete_retention_days = 7

  # pipeline-state reads Batch job states for the ensemble fallback ladder.
  grant_pipeline_batch_job_viewer = true

  # Replace or delete objects in the common bucket by hand (e.g. a bad input
  # GRIB). Common bucket only; nothing project-wide.
  common_bucket_object_admins = ["user:zfjohnson@uchicago.edu"]

  # Read-only share bucket for external collaborators (dev only).
  # Each reader sees only objects under <key>/ (ajaya/, dave/).
  # Reader service account keys are created outside Terraform.
  external_share_readers = {
    ajaya = "Ajaya Mohan, read-only (onset consultant)"
    dave  = "Dave Connelly, read-only (UC Berkeley)"
  }
  external_share_uploaders = ["user:zfjohnson@uchicago.edu"]
}

# -----------------------------------------------------------------------------
# Compute
# -----------------------------------------------------------------------------

module "compute" {
  source = "../../modules/compute"

  # Adam's DryWetCast delivery folder (UChicago Drive); see drywetcast_drive_sync.
  drive_folder_id = "1zGAcTf_kovWZvKlI1j2ud9Hrx207Sv04"

  project_id  = var.project_id
  region      = var.region
  environment = local.environment

  # The daily India run depends on these; a plan can't delete them.
  deletion_protection = true

  vpc_id         = module.networking.vpc_id
  vpc_subnetwork = module.networking.subnetwork_id

  regions = local.regions

  common_gcs_bucket     = module.storage.common_bucket_name
  region_buckets        = module.storage.region_bucket_names
  service_account_email = module.storage.pipeline_service_account_email
  service_account_id    = module.storage.pipeline_service_account_name

  external_api_secrets = local.external_api_secrets

  # Dev: use spot GPUs for model Batch jobs
  use_preemptible_gpu = true
  gencast_tpu_zone    = var.gencast_tpu_zone
  tpu_vpc_subnetwork  = module.networking.subnetwork_ids_by_region[local.gencast_tpu_region]

  # Replaces the module default map: AIFS_ENS_v2 overrides the machine type,
  # memory and run time, and runs on STANDARD (non-spot) VMs instead of the dev
  # SPOT default; the GCS mount settings match the module default.
  batch_model_resources = {
    AIFS_ENS_v2 = {
      # Two A100s (the whole a2-highgpu-2g). Prabal confirmed the products should
      # be ready by 14:00 IST, when NCMRWF runs its pipeline. On 1 GPU the GEFS
      # products landed at 13:56-13:58 IST (Oct 10-13), only 2-4 min early.
      # run_model_ENS.py runs one worker per visible GPU; runs fit ~105 s fixed
      # plus ~44 s per round of members, so 51 members in 26 rounds take ~21 min
      # instead of ~40 min on 1 GPU (~18 min sooner). The 4g stocked out on 2 of 3
      # India runs (Oct 7-8); 1g started in ~6 min on Oct 9-13.
      machine_type        = "a2-highgpu-2g"
      boot_disk_size_gb   = 300
      cpu_milli           = 24000
      memory_mib          = 174080
      install_gpu_drivers = true
      max_run_duration    = "7200s"
      mount_common_bucket = true
      gcs_mount_options = [
        "--implicit-dirs",
        "--metadata-cache-negative-ttl-secs=0",
        "--profile=aiml-checkpointing",
      ]
      provisioning_model = "STANDARD"
    }
  }

  # Container images — pulled from Artifact Registry created by storage module
  downloader_image     = "${module.storage.artifact_registry_url}/monsoon-downloader:latest"
  pipeline_state_image = "${module.storage.artifact_registry_url}/monsoon-pipeline-state:latest"
  blend_image          = "${module.storage.artifact_registry_url}/monsoon-blend:latest"
  sync_image           = "${module.storage.artifact_registry_url}/monsoon-sync:latest"
  aifs_v2_image        = "${module.storage.artifact_registry_url}/monsoon-aifs-v2:latest"
  aifs_ens_v2_image    = "${module.storage.artifact_registry_url}/monsoon-aifs-ens-v2:latest"
  neuralgcm_image      = "${module.storage.artifact_registry_url}/monsoon-neuralgcm:latest"
  gencast_image        = "${module.storage.artifact_registry_url}/monsoon-gencast:latest"
  tpu_dispatch_image   = "${module.storage.artifact_registry_url}/monsoon-tpu-dispatch:latest"
  drywetcast_image     = "${module.storage.artifact_registry_url}/monsoon-drywetcast:latest"
  # Created at :latest; the Build's deploy-drywetcast-fallback step then pins
  # each build's digest (Terraform ignores image changes).
  drywetcast_fallback_image = "${module.storage.artifact_registry_url}/monsoon-drywetcast-fallback:latest"

  # NCMRWF key: the existing ncmrwf-api-key secret, referenced (not managed) by the job.
  drywetcast_ncmrwf_secret_id = "ncmrwf-api-key"
  pipeline_state_env = {
    DRYWETCAST_NCMRWF_CUTOFF_UTC = var.drywetcast_ncmrwf_cutoff_utc
    DELIVERY_CHECKS = jsonencode({
      for name, check in local.delivery_checks : name => { items = check.items }
    })
    # What pipeline-state needs to find the ladder's jobs (not their specs).
    ENSEMBLE_LADDER = jsonencode({
      for model, ladder in local.ensemble_ladder : model => {
        project_id     = var.project_id
        primary_region = var.region
        marker_region  = ladder.marker_region
        after_minutes  = ladder.after_minutes
        force          = ladder.force
        steps          = [for step in ladder.steps : { name = step.name, region = step.region }]
      }
    })
  }

  depends_on = [module.networking, module.storage]
}

# -----------------------------------------------------------------------------
# Ensemble fallback ladder
# -----------------------------------------------------------------------------

# If the India ensemble's 2-GPU job hasn't started 10 min after it was submitted
# (a normal start takes ~6-6.5 min), the same 2-GPU job (fb1) is queued in
# ensemble_fallback_region and, at the same time, a 1-GPU job (fb2) in
# us-central1. The primary stays queued: the first job to start claims the
# date and the others are cancelled. fb1 still delivers by 14:00 IST
# (~08:21-08:27 UTC); fb2 runs ~40 min, so an fb2 day is ~5-10 min late
# (estimated from Oct 21 and 30; ~20-25 min when fb2 was queued 10 min later).
locals {
  ensemble_ladder = {
    AIFS_ENS_v2 = {
      marker_region = "india"
      after_minutes = var.ensemble_ladder_after_minutes
      force         = var.ensemble_ladder_force
      steps = [
        {
          name   = "fb1"
          region = var.ensemble_fallback_region
          subnet = module.networking.subnetwork_ids_by_region[var.ensemble_fallback_region]
          # Same shape as the primary (dev batch_model_resources above).
          machine_type     = "a2-highgpu-2g"
          cpu_milli        = 24000
          memory_mib       = 174080
          gpu_count        = 2
          max_run_duration = "7200s"
          # No full-field mirror from another region: ~54 GB of small cross-region
          # writes (~$1/run, slower). The India store is built from local output.
          upload_full_field = false
        },
        {
          name              = "fb2"
          region            = var.region
          subnet            = module.networking.subnetwork_id
          machine_type      = "a2-highgpu-1g"
          cpu_milli         = 12000
          memory_mib        = 87040
          gpu_count         = 1
          max_run_duration  = "10800s" # ~40 min run; the 1g limit before #25
          upload_full_field = true     # same region as the bucket
        },
      ]
    }
  }
}

# -----------------------------------------------------------------------------
# Orchestration
# -----------------------------------------------------------------------------

module "orchestration" {
  source = "../../modules/orchestration"

  project_id  = var.project_id
  region      = var.region
  environment = local.environment

  # The daily India run depends on these; a plan can't delete them.
  deletion_protection = true

  regions           = local.regions
  full_field_models = setsubtract(toset(["AIFS_single_v2", "AIFS_ENS_v2", "neuralgcm"]), local.disabled_model_ids)

  # Extra Batch environment per model; read by run_model_ENS.py (PR #11).
  batch_model_env = {
    AIFS_ENS_v2 = {
      AIFS_ENS_N_MEMBERS       = "51"
      AIFS_ENS_LEAD_TIME_HOURS = "168"
    }
  }

  # Dev: less frequent runs
  pipeline_schedule       = "0 8-14 * * *" # hourly 08:00-14:00 UTC, daily
  scheduler_paused        = var.scheduler_paused
  call_log_level          = "LOG_ALL_CALLS"
  execution_history_level = "EXECUTION_HISTORY_DETAILED"

  # Every 5 min 07:00-07:55 to start as soon as ECMWF 00z is published (~07:34),
  # and at :30 from 08:30 to 13:30 so, with the hourly passes, a DryWetCast NCMRWF
  # poll can start every 30 min (NEPS has landed between ~09:00 and ~10:00). The
  # early window stops before the ensemble finishes (~08:25) so no 5-min pass
  # relaunches DryWetCast off the :00/:30 grid; a late ECMWF day is still picked
  # up by the 08:00 and 08:30 passes.
  extra_pipeline_schedules = {
    early       = "*/5 7 * * *"
    ncmrwf-half = "30 8-13 * * *"
  }

  # Delivery checks (ensemble 08:25, GEFS products 08:30, NCMRWF products
  # 14:30 UTC by default), and a retry cap so a failing ensemble isn't
  # resubmitted on every hourly pass.
  delivery_checks = {
    for name, check in local.delivery_checks : name => {
      schedule = format(
        "%d %d * * *",
        tonumber(split(":", check.time)[1]),
        tonumber(split(":", check.time)[0]),
      )
    }
  }
  ensemble_ladder = local.ensemble_ladder
  batch_model_max_attempts = {
    AIFS_ENS_v2 = var.ensemble_max_attempts
  }

  cloud_run_services            = module.compute.cloud_run_services
  pipeline_state_service_name   = module.compute.pipeline_state_service_name
  pipeline_state_url            = module.compute.pipeline_state_url
  batch_job_template            = module.compute.batch_job_template
  gencast_tpu_dispatch_template = module.compute.gencast_tpu_dispatch_template
  common_bucket                 = module.storage.common_bucket_name
  region_buckets                = module.storage.region_bucket_names

  pipeline_service_account_id    = module.storage.pipeline_service_account_name
  pipeline_service_account_email = module.storage.pipeline_service_account_email
}

# -----------------------------------------------------------------------------
# Cloud Build default service account — needs Cloud Run patch rights so the
# build's per-image deploy steps in cloudbuild.yaml can roll services/jobs
# to the just-pushed digest.
# -----------------------------------------------------------------------------

data "google_project" "current" {
  project_id = var.project_id
}

locals {
  cloudbuild_default_sa = "serviceAccount:${data.google_project.current.number}@cloudbuild.gserviceaccount.com"
}

resource "google_project_iam_member" "cloudbuild_run_developer" {
  project = var.project_id
  role    = "roles/run.developer"
  member  = local.cloudbuild_default_sa
}

resource "google_project_iam_member" "cloudbuild_service_account_user" {
  project = var.project_id
  role    = "roles/iam.serviceAccountUser"
  member  = local.cloudbuild_default_sa
}

# -----------------------------------------------------------------------------
# Monitoring
# -----------------------------------------------------------------------------

module "monitoring" {
  source = "../../modules/monitoring"

  project_id  = var.project_id
  region      = var.region
  environment = local.environment

  enable_alerts                  = true
  enable_delivery_alert          = true
  enable_ensemble_fallback_alert = true
  # The monsoon-dev-drywetcast-fallback job exists (compute drywetcast_fallback_image).
  enable_drywetcast_fallback_alert = true
  notification_emails              = ["zachary.freitag.johnson7@gmail.com"]

  depends_on = [module.orchestration]
}

# -----------------------------------------------------------------------------
# Outputs
# -----------------------------------------------------------------------------

output "common_bucket" {
  description = "Common data bucket name"
  value       = module.storage.common_bucket_name
}

output "region_buckets" {
  description = "Per-region data bucket names"
  value       = module.storage.region_bucket_names
}

output "workflow_url" {
  description = "Cloud Workflow execution URL"
  value       = module.orchestration.workflow_url
}
