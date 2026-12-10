"""The operational buckets, Cloud Run resources and workflow can't be deleted by a plan.

Dev runs the India pilot, so these protections must not depend on the
environment name.
"""

import re
import unittest
from pathlib import Path

from test_workflow_template_contract import hcl_block

TERRAFORM = Path(__file__).resolve().parents[1] / "terraform"


def read(relative: str) -> str:
    return (TERRAFORM / relative).read_text()


class BucketSafetyTest(unittest.TestCase):
    def test_common_and_region_buckets_are_protected(self):
        storage = read("modules/storage/main.tf")
        for opening in (
            'resource "google_storage_bucket" "common" {',
            'resource "google_storage_bucket" "region" {',
        ):
            with self.subTest(bucket=opening):
                block = hcl_block(storage, opening)
                self.assertIn("force_destroy = var.bucket_force_destroy", block)
                self.assertNotIn("var.environment ==", block)
                self.assertRegex(block, r"lifecycle \{\s*prevent_destroy = true\s*\}")
                self.assertIn(
                    "retention_duration_seconds = var.soft_delete_retention_days * 86400",
                    block,
                )

    def test_safe_defaults(self):
        variables = read("modules/storage/variables.tf")
        force = hcl_block(variables, 'variable "bucket_force_destroy" {')
        self.assertRegex(force, r"default\s+= false")
        soft = hcl_block(variables, 'variable "soft_delete_retention_days" {')
        self.assertRegex(soft, r"default\s+= 7")

    def test_dev_keeps_the_protection(self):
        dev = read("environments/dev/main.tf")
        storage = hcl_block(dev, 'module "storage" {')
        self.assertRegex(storage, r"bucket_force_destroy\s+= false")
        self.assertRegex(
            storage, r"soft_delete_retention_days\s+= ([7-9]|[1-8][0-9]|90)\b"
        )


class DeletionProtectionTest(unittest.TestCase):
    def test_resources_use_the_variable(self):
        compute = read("modules/compute/main.tf")
        for opening in (
            'resource "google_cloud_run_v2_job" "pipeline_jobs" {',
            'resource "google_cloud_run_v2_service" "pipeline_state" {',
        ):
            with self.subTest(resource=opening):
                self.assertIn(
                    "deletion_protection = var.deletion_protection",
                    hcl_block(compute, opening),
                )
        workflow = hcl_block(
            read("modules/orchestration/main.tf"),
            'resource "google_workflows_workflow" "main_pipeline" {',
        )
        self.assertRegex(workflow, r"deletion_protection\s+= var\.deletion_protection")

    def test_no_protection_depends_on_the_environment_name(self):
        # The share bucket (copies for external readers) is out of scope.
        for module in ("compute", "orchestration"):
            with self.subTest(module=module):
                text = read(f"modules/{module}/main.tf")
                self.assertIsNone(
                    re.search(
                        r"(force_destroy|deletion_protection)\s*=\s*var\.environment",
                        text,
                    )
                )

    def test_defaults_and_dev(self):
        for module in ("compute", "orchestration"):
            with self.subTest(module=module):
                block = hcl_block(
                    read(f"modules/{module}/variables.tf"),
                    'variable "deletion_protection" {',
                )
                self.assertRegex(block, r"default\s+= true")
                dev_block = hcl_block(
                    read("environments/dev/main.tf"), f'module "{module}" {{'
                )
                self.assertRegex(dev_block, r"deletion_protection\s+= true")


if __name__ == "__main__":
    unittest.main()
