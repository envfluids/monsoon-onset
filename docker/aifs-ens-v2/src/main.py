"""
Monsoon AIFS ensemble v2 GCS wrapper.

Runs the AIFS_ENS_v2 science entrypoint and per-region post-processing. Cloud
paths use the exact versioned model name.
"""

import concurrent.futures
import json
import logging
import os
import subprocess
import sys
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path

import click
from google.api_core.exceptions import PreconditionFailed
from google.cloud import storage
from src.grib_dedupe import GribDuplicateConflict, dedupe_file

LOG_FORMAT = (
    "%(asctime)s - %(levelname)s - %(name)s - "
    "%(pathname)s:%(lineno)d - %(message)s"
)

logging.basicConfig(level=logging.INFO, format=LOG_FORMAT)
logger = logging.getLogger(__name__)

REPO_ROOT = Path("/app")
AIFS_UTILS = REPO_ROOT / "AIFS" / "utils"
IC_ECMWF_DIR = REPO_ROOT / "IC" / "output" / "ecmwf"
MODEL_CONFIG_PATH = REPO_ROOT / "config" / "models.json"
COMMON_BUCKET_MOUNT = Path("/mnt/disks/common")

MODEL_NAME = "AIFS_ENS_v2"
RUN_SCRIPT = "run_model_ENS.py"
INDIA_STORE_REGION = "india"
OUTPUT_SUFFIX = ".zarr"
SPARSE_DOWNLOAD_NAME = "9533e90f8433424400ab53c7fafc87ba1a04453093311c0b5bd0b35fedc1fb83.npz"
SPARSE_RUN_NAME = "7f0be51c7c1f522592c7639e0d3f95bcbff8a044292aa281c1e73b842736d9bf.npz"
AIFS_ENS_MIRROR_WORKERS = os.environ.get("AIFS_ENS_MIRROR_WORKERS", "16")
GCS_UPLOAD_WORKERS = int(os.environ.get("AIFS_GCS_UPLOAD_WORKERS", "16"))
# Ladder claim: attempts before giving up, first backoff (doubled each retry)
# and the per-request timeout. The client's own retries are off (retry=None),
# so these bound the delay: ~15 s of backoff plus the timeouts.
CLAIM_ATTEMPTS = 3
CLAIM_BACKOFF_SECONDS = 5
CLAIM_TIMEOUT_SECONDS = 30


def _client():
    return storage.Client()


def _ladder_claim_owner(common_bucket: str, claim_object: str, job_id: str) -> str:
    """Create the claim if it is free; return the job id that owns it."""
    blob = _client().bucket(common_bucket).blob(claim_object)
    claim = {"job_id": job_id, "claimed_utc": datetime.now(timezone.utc).isoformat()}
    try:
        blob.upload_from_string(
            json.dumps(claim),
            content_type="application/json",
            if_generation_match=0,
            timeout=CLAIM_TIMEOUT_SECONDS,
            retry=None,
        )
    except PreconditionFailed:
        claim = json.loads(
            blob.download_as_text(timeout=CLAIM_TIMEOUT_SECONDS, retry=None)
        )
        winner = str(claim.get("job_id", ""))
        if winner == job_id:
            logger.info("ENSEMBLE_LADDER_RECLAIMED %s (retry of the winner)", job_id)
        return winner
    logger.info(
        "ENSEMBLE_LADDER_CLAIMED gs://%s/%s for %s", common_bucket, claim_object, job_id
    )
    return job_id


def claim_ladder_win(common_bucket: str, model: str, date: str) -> bool:
    """Claim the date for this job if it is part of a fallback ladder.

    The workflow may queue the same forecast in several Batch jobs; the first
    one to start creates the winner object (create-only) and the others stop
    here, before downloading or writing anything. A retry of the winner (same
    job id) keeps its claim. Without ENSEMBLE_CLAIM_OBJECT there is no ladder.

    If GCS can't be reached after CLAIM_ATTEMPTS (403, 429, 5xx, timeout...),
    the primary runs without a claim and the fallback jobs exit, so a storage
    outage neither fails a normal day nor produces two runs.
    """
    claim_object = os.environ.get("ENSEMBLE_CLAIM_OBJECT", "")
    if not claim_object:
        return True
    job_id = os.environ["LADDER_JOB_ID"]
    # Same id the workflow gives the primary; fallback jobs add "-<step>".
    primary_job_id = f"{model.lower().replace('_', '-')}-{date.replace('T', '-')}"
    for attempt in range(1, CLAIM_ATTEMPTS + 1):
        try:
            winner = _ladder_claim_owner(common_bucket, claim_object, job_id)
            break
        except Exception as exc:  # noqa: BLE001 - any GCS failure is retried
            logger.warning(
                "Ladder claim attempt %d/%d for %s failed: %r",
                attempt,
                CLAIM_ATTEMPTS,
                job_id,
                exc,
            )
            if attempt < CLAIM_ATTEMPTS:
                time.sleep(CLAIM_BACKOFF_SECONDS * 2 ** (attempt - 1))
    else:
        if job_id == primary_job_id:
            logger.error(
                "ENSEMBLE_LADDER_CLAIM_UNAVAILABLE gs://%s/%s: primary %s runs without a claim",
                common_bucket,
                claim_object,
                job_id,
            )
            return True
        logger.error(
            "ENSEMBLE_LADDER_CLAIM_UNAVAILABLE gs://%s/%s: fallback %s exits without running",
            common_bucket,
            claim_object,
            job_id,
        )
        return False
    if winner == job_id:
        return True
    logger.warning(
        "ENSEMBLE_LADDER_LOST %s to %s; exiting without running", job_id, winner
    )
    return False


def download_gcs_file(bucket_name: str, gcs_path: str, local_path: Path) -> None:
    local_path.parent.mkdir(parents=True, exist_ok=True)
    _client().bucket(bucket_name).blob(gcs_path).download_to_filename(str(local_path))
    logger.info("Downloaded gs://%s/%s -> %s", bucket_name, gcs_path, local_path)


def write_gcs_text(bucket_name: str, gcs_path: str, content: str) -> None:
    _client().bucket(bucket_name).blob(gcs_path).upload_from_string(content)
    logger.info("Wrote gs://%s/%s", bucket_name, gcs_path)


def upload_file(bucket_name: str, local_path: Path, gcs_path: str) -> None:
    _client().bucket(bucket_name).blob(gcs_path).upload_from_filename(str(local_path))
    logger.info("Uploaded %s -> gs://%s/%s", local_path, bucket_name, gcs_path)


def upload_directory(bucket_name: str, local_dir: Path, gcs_prefix: str) -> None:
    local_files = [path for path in local_dir.rglob("*") if path.is_file()]
    logger.info(
        "Uploading %d files from %s to gs://%s/%s with %d workers",
        len(local_files),
        local_dir,
        bucket_name,
        gcs_prefix,
        GCS_UPLOAD_WORKERS,
    )
    with concurrent.futures.ThreadPoolExecutor(max_workers=GCS_UPLOAD_WORKERS) as executor:
        futures = [
            executor.submit(_upload_directory_file, bucket_name, local_dir, path, gcs_prefix)
            for path in local_files
        ]
        for future in concurrent.futures.as_completed(futures):
            future.result()


def _upload_directory_file(
    bucket_name: str, local_dir: Path, local_file: Path, gcs_prefix: str
) -> None:
    relative = local_file.relative_to(local_dir)
    gcs_path = f"{gcs_prefix}/{relative}"
    _client().bucket(bucket_name).blob(gcs_path).upload_from_filename(str(local_file))
    logger.info("Uploaded %s -> gs://%s/%s", local_file, bucket_name, gcs_path)


@click.command()
@click.option("--date", envvar="DATE", required=True)
@click.option(
    "--model",
    envvar="MODEL",
    default=MODEL_NAME,
    type=click.Choice([MODEL_NAME], case_sensitive=True),
)
@click.option("--regions", envvar="FORECAST_REGIONS", required=True)
@click.option("--common-bucket", envvar="GCS_COMMON_BUCKET", required=True)
@click.option("--region-buckets", envvar="GCS_REGION_BUCKETS", required=True)
@click.option(
    "--upload-full-field",
    envvar="UPLOAD_FULL_FIELD",
    type=lambda v: str(v).lower() == "true",
    default=True,
)
def main(date, model, regions, common_bucket, region_buckets, upload_full_field):
    regions = json.loads(regions)
    region_buckets = json.loads(region_buckets)

    logger.info(
        "AIFS ENS v2 shim: model=%s date=%s regions=%s upload_full_field=%s",
        model,
        date,
        regions,
        upload_full_field,
    )

    if not claim_ladder_win(common_bucket, model, date):
        return
    _setup_directories(regions, model)
    _download_inputs(date, model, common_bucket)
    zarr_mirror_target = _zarr_mirror_target(date, model, upload_full_field)
    _run_inference(date, model, zarr_mirror_target)
    if zarr_mirror_target is not None:
        logger.info("AIFS ENS v2 full-field Zarr was mirrored through GCS FUSE")
    elif upload_full_field:
        _upload_full_field(date, model, common_bucket)
    else:
        logger.info("UPLOAD_FULL_FIELD=false; skipping full-field upload")

    # Regions are independent: a failed region gets no upload and no marker, the
    # others still finish, and the job fails at the end.
    failed_regions = []
    for region in regions:
        try:
            _process_region(date, model, region, region_buckets, common_bucket)
        except Exception:
            logger.exception(
                "Region %s failed; continuing with remaining regions", region
            )
            failed_regions.append(region)
    if failed_regions:
        raise click.ClickException(
            f"Region processing failed for: {', '.join(failed_regions)}"
        )


def _process_region(
    aifs_date: str, model: str, region: str, region_buckets: dict, common_bucket: str
) -> None:
    if region not in region_buckets:
        raise click.ClickException(f"No bucket configured for region {region!r}")
    if region == INDIA_STORE_REGION:
        # post_process_india expects the deterministic `step` dim and fails on
        # ensemble output; India gets only the validated DryWetCast store.
        _run_india_store(aifs_date, model)
    else:
        _run_post_process(aifs_date, model, region)
    _upload_region_outputs(aifs_date, model, region, region_buckets[region])
    _write_completion_marker(aifs_date, model, region, common_bucket)


def _setup_directories(regions: list[str], model: str) -> None:
    base = [
        IC_ECMWF_DIR,
        AIFS_UTILS.parent / "output" / "raw" / model,
        AIFS_UTILS.parent / "weights",
        AIFS_UTILS.parent / "EKR" / "mir_16_linear",
        AIFS_UTILS.parent / "data",
        AIFS_UTILS.parent / "grids",
    ]
    for region in regions:
        for subdir in ("tp", "sji", "tcw"):
            base.append(AIFS_UTILS.parent / "output" / region / model / subdir)
    for path in base:
        path.mkdir(parents=True, exist_ok=True)


def _download_inputs(aifs_date: str, model: str, common_bucket: str) -> None:
    for filename in _expected_ecmwf_grib_names(aifs_date, model):
        download_gcs_file(
            common_bucket,
            f"ic/ecmwf/{aifs_date}/grib/{filename}",
            IC_ECMWF_DIR / filename,
        )
        _dedupe_grib(IC_ECMWF_DIR / filename)

    weight_name = _model_config(model)["weights"]
    download_gcs_file(
        common_bucket,
        f"weights/aifs/{weight_name}",
        AIFS_UTILS.parent / "weights" / weight_name,
    )

    for sparse in (SPARSE_DOWNLOAD_NAME, SPARSE_RUN_NAME):
        download_gcs_file(
            common_bucket,
            f"weights/aifs/EKR/mir_16_linear/{sparse}",
            AIFS_UTILS.parent / "EKR" / "mir_16_linear" / sparse,
        )


def _dedupe_grib(path: Path) -> None:
    """Drop duplicate messages that AIFS would stack into a wrong-shaped field.

    A resolved duplicate is logged with GRIB_DUPLICATES_RESOLVED; duplicates
    that are different fields stop the job with GRIB_DUPLICATES_CONFLICT. Both
    raise the "Ensemble Input Duplicates" alert.
    """
    try:
        dropped = dedupe_file(path)
    except GribDuplicateConflict as exc:
        logger.error("%s", exc)
        raise click.ClickException(str(exc)) from exc
    if dropped:
        logger.warning("%s: dropped %d duplicate GRIB message(s)", path.name, dropped)


def _model_config(model: str) -> dict:
    with open(MODEL_CONFIG_PATH, encoding="utf-8") as f:
        config = json.load(f)
    return config[model]


def _expected_ecmwf_grib_names(date_str: str, model: str) -> list[str]:
    model_config = _model_config(model)
    date = datetime.strptime(date_str, "%Y%m%dT%H")
    deltas = sorted({0, int(model_config["ic_timedelta"])}, reverse=True)
    filenames = []
    for stream in model_config["ic_streams"]:
        for delta in deltas:
            target = date - timedelta(hours=delta)
            filenames.append(target.strftime(f"%Y%m%d%H0000-0h-{stream}-fc.grib2"))
    return filenames


def _zarr_mirror_target(aifs_date: str, model: str, upload_full_field: bool) -> Path | None:
    if not upload_full_field:
        return None
    if not COMMON_BUCKET_MOUNT.is_dir():
        raise RuntimeError(
            "AIFS ENS v2 full-field upload requires the GCS FUSE mount at "
            f"{COMMON_BUCKET_MOUNT}, but it is unavailable."
        )
    target = COMMON_BUCKET_MOUNT / "full_field" / model / aifs_date / f"init_{aifs_date}.zarr"
    logger.info("AIFS ENS v2 full-field Zarr mirror target: %s", target)
    return target


def _run_inference(
    aifs_date: str, model: str, zarr_mirror_target: Path | None = None
) -> None:
    env = {**os.environ, "PYTHONPATH": str(AIFS_UTILS)}
    if zarr_mirror_target is not None:
        env["AIFS_ENS_ZARR_MIRROR_TARGET"] = str(zarr_mirror_target)
        env["AIFS_ENS_ZARR_MIRROR_WORKERS"] = AIFS_ENS_MIRROR_WORKERS
    command = [sys.executable, RUN_SCRIPT, "--date", aifs_date, "--model", model]
    logger.info("Running inference: %s", " ".join(command))
    subprocess.run(command, cwd=AIFS_UTILS, check=True, env=env)


def _run_post_process(aifs_date: str, model: str, region: str) -> None:
    env = {**os.environ, "PYTHONPATH": str(AIFS_UTILS)}
    command = [
        sys.executable,
        "post_process.py",
        "--date",
        aifs_date,
        "--model",
        model,
        "--region",
        region,
    ]
    logger.info("Running post-process: %s", " ".join(command))
    subprocess.run(command, cwd=AIFS_UTILS, check=True, env=env)


def _run_india_store(aifs_date: str, model: str) -> None:
    """Build and validate init_<YYYYMMDD>T00.zarr under AIFS/output/india/<model>/drywetcast/.

    A failed build or validation raises, so nothing is uploaded and no done
    marker is written for India.
    """
    env = {**os.environ, "PYTHONPATH": str(AIFS_UTILS)}
    command = [sys.executable, "india_store.py", "--date", aifs_date, "--model", model]
    logger.info("Building India store: %s", " ".join(command))
    subprocess.run(command, cwd=AIFS_UTILS, check=True, env=env)


def _upload_full_field(aifs_date: str, model: str, common_bucket: str) -> None:
    raw_path = AIFS_UTILS.parent / "output" / "raw" / model / f"init_{aifs_date}{OUTPUT_SUFFIX}"
    target = f"full_field/{model}/{aifs_date}/init_{aifs_date}{OUTPUT_SUFFIX}"
    if raw_path.is_dir():
        upload_directory(common_bucket, raw_path, target)
    elif raw_path.is_file():
        upload_file(common_bucket, raw_path, target)
    else:
        raise RuntimeError(f"Expected raw forecast output is missing: {raw_path}")


def _upload_region_outputs(aifs_date: str, model: str, region: str, region_bucket: str) -> None:
    local_dir = AIFS_UTILS.parent / "output" / region
    if not local_dir.exists():
        logger.warning("Region output directory is missing: %s", local_dir)
        return
    upload_directory(region_bucket, local_dir, f"output/{model}/{aifs_date}")


def _write_completion_marker(aifs_date: str, model: str, region: str, common_bucket: str) -> None:
    write_gcs_text(common_bucket, f"intermediate/{model}_{region}_{aifs_date}_done", "done")


if __name__ == "__main__":
    main()
