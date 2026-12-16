# -----------------------------------------------------------------------------
# Orchestration Module Variables
# -----------------------------------------------------------------------------

variable "project_id" {
  description = "GCP project ID"
  type        = string
}

variable "region" {
  description = "GCP region"
  type        = string
}

variable "environment" {
  description = "Environment name (dev, prod)"
  type        = string
}

variable "deletion_protection" {
  description = "Refuse to delete the pipeline workflow. Set false in its own apply before removing one on purpose."
  type        = bool
  default     = true
}

variable "name_prefix" {
  description = "Prefix for resource names"
  type        = string
  default     = "monsoon"
}

variable "regions" {
  description = "Per-region forecast configuration (models, stages, sync spec)"
  type = map(object({
    models = list(string)
    stages = list(string)
    sync = object({
      rules     = list(string)
      git_push  = bool
      date_kind = string
    })
  }))
}

variable "full_field_models" {
  description = "Models whose full-field raw forecast should be uploaded to the common bucket"
  type        = set(string)
  default     = ["AIFS_single_v2", "AIFS_ENS_v2"]
}

variable "batch_model_env" {
  description = "Extra environment variables for a model's Batch job, as model → {NAME = value}. Added after the standard variables the workflow sets for every model."
  type        = map(map(string))
  default     = {}

  validation {
    condition = alltrue(flatten([
      for model, env in var.batch_model_env : [
        for name in keys(env) :
        can(regex("^[A-Z_][A-Z0-9_]*$", name)) && !contains([
          "DATE", "MODEL", "FORECAST_REGIONS", "GCS_COMMON_BUCKET", "GCS_REGION_BUCKETS",
          "REGION_MODELS", "REGIONS", "PROJECT_ID", "UPLOAD_FULL_FIELD",
        ], name)
      ]
    ]))
    error_message = "batch_model_env names must match ^[A-Z_][A-Z0-9_]*$ and must not repeat a standard workflow variable (DATE, MODEL, FORECAST_REGIONS, GCS_COMMON_BUCKET, GCS_REGION_BUCKETS, REGION_MODELS, REGIONS, PROJECT_ID, UPLOAD_FULL_FIELD)."
  }
}

variable "extra_pipeline_schedules" {
  description = "Additional pipeline passes, as name suffix → cron (UTC). Each becomes its own Cloud Scheduler job with the same target as pipeline_schedule; overlapping passes are safe."
  type        = map(string)
  default     = {}
}

variable "batch_model_max_attempts" {
  description = "Per-model cap on Batch attempts per job id (date): after this many, a FAILED/CANCELLED job is no longer deleted and resubmitted, and BATCH_RETRY_CAP is logged. Models not listed are unlimited."
  type        = map(number)
  default     = {}

  validation {
    condition     = alltrue([for n in values(var.batch_model_max_attempts) : n >= 1 && floor(n) == n])
    error_message = "batch_model_max_attempts values must be whole numbers >= 1."
  }
}

variable "delivery_checks" {
  description = "Delivery checks by name, each with its cron schedule (UTC). Each gets a scheduler job that runs the workflow with action=check_delivery; what a check looks for is pipeline-state's DELIVERY_CHECKS. {} creates none."
  type = map(object({
    schedule = string
  }))
  default = {}

  validation {
    condition     = alltrue([for name in keys(var.delivery_checks) : can(regex("^[a-z][a-z0-9_]*$", name))])
    error_message = "delivery_checks names must start with a lowercase letter and use only lowercase letters, digits or underscores."
  }
}

variable "ensemble_ladder" {
  description = <<-EOT
    Fallback ladder per Batch model ({} = off). When the model's job hasn't
    started after_minutes after it was submitted, every step's job is added
    beside it (same forecast, another machine or region); the first job to
    start claims the date and the others are cancelled. Step names are the job
    id suffix (<model job id>-<name>). force (tests only) submits that step at
    once and gives it the claim.
  EOT
  type = map(object({
    marker_region = string
    after_minutes = number
    force         = optional(string, "")
    steps = list(object({
      name              = string
      region            = string
      subnet            = string
      machine_type      = string
      cpu_milli         = number
      memory_mib        = number
      gpu_count         = number
      max_run_duration  = string
      upload_full_field = bool
    }))
  }))
  default = {}

  validation {
    condition = alltrue(flatten([
      for model, ladder in var.ensemble_ladder : concat(
        [ladder.after_minutes >= 1, length(ladder.steps) >= 1],
        [ladder.force == "" || contains([for step in ladder.steps : step.name], ladder.force)],
        [for step in ladder.steps : can(regex("^fb[0-9]$", step.name))],
      )
    ]))
    error_message = "ensemble_ladder: after_minutes >= 1, at least one step, step names fb0-fb9, and force empty or a step name."
  }
}

variable "ensemble_ladder_schedule" {
  description = "Cron (UTC) for the fallback-ladder check (action=check_ensemble); only created when ensemble_ladder is set."
  type        = string
  default     = "*/2 7-9 * * *"
}

variable "pipeline_schedule" {
  description = "Cron schedule for pipeline trigger"
  type        = string
  default     = "*/15 * * * *"
}

variable "scheduler_paused" {
  description = "Pause the pipeline Cloud Scheduler job. Null leaves the paused state unmanaged."
  type        = bool
  default     = null
}

variable "call_log_level" {
  description = "Workflow call log level (LOG_ALL_CALLS, LOG_ERRORS_ONLY, LOG_NONE)"
  type        = string
  default     = "LOG_NONE"
}

variable "execution_history_level" {
  description = "Workflow execution history level"
  type        = string
  default     = "EXECUTION_HISTORY_LEVEL_UNSPECIFIED"
}

variable "common_bucket" {
  description = "Common GCS bucket for ICs, weights, full-field forecasts, intermediate markers"
  type        = string
}

variable "region_buckets" {
  description = "Map of forecast region to region-specific GCS bucket"
  type        = map(string)
}

variable "pipeline_service_account_id" {
  description = "Full resource ID of the pipeline service account for impersonation binding"
  type        = string
}

variable "pipeline_service_account_email" {
  description = "Email of the pipeline service account used by Batch jobs"
  type        = string
}

variable "cloud_run_services" {
  description = "Map of Cloud Run job configurations"
  type = map(object({
    name = string
    id   = string
  }))
}

variable "pipeline_state_service_name" {
  description = "Cloud Run service name for the pipeline-state service"
  type        = string
}

variable "pipeline_state_url" {
  description = "Cloud Run service URL for the pipeline-state service"
  type        = string
}

variable "batch_job_template" {
  description = "Cloud Batch job template configuration"
  type = object({
    project        = string
    region         = string
    machine_type   = string
    gpu_type       = string
    gpu_count      = number
    os_image       = string
    boot_disk_gb   = number
    boot_disk_type = optional(string)
    max_attempts   = number
    model_resources = map(object({
      machine_type        = string
      boot_disk_size_gb   = optional(number)
      boot_disk_type      = optional(string)
      cpu_milli           = optional(number)
      memory_mib          = optional(number)
      gpu_type            = optional(string)
      gpu_count           = optional(number)
      install_gpu_drivers = bool
      max_run_duration    = string
      mount_common_bucket = bool
      gcs_mount_options   = list(string)
      provisioning_model  = string
    }))
    image_streaming   = bool
    preemptible       = bool
    aifs_v2_image     = string
    aifs_ens_v2_image = string
    neuralgcm_image   = string
    blend_image       = string
    gencast_image     = string
    vpc_network       = string
    vpc_subnet        = string
  })
}

variable "gencast_tpu_dispatch_template" {
  description = "TPU dispatch template for GenCast inference"
  type = object({
    zone                   = string
    accelerator_type       = string
    runtime_version        = string
    spot                   = bool
    max_attempts           = number
    poll_interval_seconds  = number
    queue_timeout_seconds  = number
    run_timeout_seconds    = number
    request_valid_duration = string
    workload_image         = string
    artifact_registry_host = string
    global_device_count    = number
    local_device_count     = number
    process_count          = number
    vpc_network            = string
    vpc_subnet             = string
  })
}
