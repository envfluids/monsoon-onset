"""Duplicate GRIB messages in the AIFS ENS v2 inputs (docker/aifs-ens-v2/src/grib_dedupe.py).

The 20261201T00 18z oper file had two snow-depth messages, one field packed at
12 and at 9 bits, and inference failed with "Field sd has the wrong shape".
"""

import importlib.util
import sys
import unittest
from pathlib import Path
from unittest import mock

import numpy as np

REPO_ROOT = Path(__file__).resolve().parents[1]
MODULE_PATH = REPO_ROOT / "docker/aifs-ens-v2/src/grib_dedupe.py"


def load_module():
    name = "grib_dedupe_under_test"
    spec = importlib.util.spec_from_file_location(name, MODULE_PATH)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module  # dataclasses look the module up by name
    spec.loader.exec_module(module)
    return module


gd = load_module()

SD = ("sd", "surface", "0", "20261130", "1800", "0", "0")
TWO_T = ("2t", "surface", "0", "20261130", "1800", "0", "0")
SECTIONS = ("s1", "s3", "s4")


def message(index, key, values, bits=12, raw=None, sections=SECTIONS, missing=None):
    values = np.asarray(values, dtype=float)
    # packingError for simple packing over [0, 10]: half a quantization step.
    packing_error = 10.0 / (2**bits) / 2
    return gd.GribMessage(
        index=index,
        key=key,
        raw=raw if raw is not None else f"{index}-{bits}".encode(),
        edition=2,
        sections=sections,
        bits_per_value=bits,
        packing_error=packing_error,
        values=values,
        missing=np.zeros(values.shape, bool)
        if missing is None
        else np.asarray(missing),
    )


def quantize(values, bits):
    step = 10.0 / (2**bits)
    return np.round(np.asarray(values) / step) * step


class ResolveTest(unittest.TestCase):
    def setUp(self):
        self.field = np.linspace(0, 10, 50) ** 0.5 * 3.1

    def test_no_duplicates_kept_as_is_without_warning(self):
        messages = [message(1, TWO_T, [1, 2]), message(2, SD, [3, 4])]
        with self.assertNoLogs(gd.logger, level="WARNING"):
            kept = gd.resolve(messages, "f.grib2")
        self.assertEqual([m.index for m in kept], [1, 2])

    def test_byte_identical_copies_keep_the_first(self):
        messages = [
            message(1, TWO_T, [1, 2]),
            message(2, SD, [3, 4], raw=b"same"),
            message(3, SD, [3, 4], raw=b"same"),
        ]
        with self.assertLogs(gd.logger, level="WARNING") as logs:
            kept = gd.resolve(messages, "f.grib2")
        self.assertEqual([m.index for m in kept], [1, 2])
        self.assertIn(gd.RESOLVED_TOKEN, logs.output[0])
        self.assertIn("byte-identical", logs.output[0])
        self.assertIn("shortName=sd", logs.output[0])

    def test_repacked_field_keeps_the_most_bits_whatever_the_order(self):
        # The 20261201 case: the less precise copy can come first.
        low = message(62, SD, quantize(self.field, 9), bits=9)
        high = message(63, SD, quantize(self.field, 12), bits=12)
        with self.assertLogs(gd.logger, level="WARNING") as logs:
            kept = gd.resolve([low, high], "20261130180000-0h-oper-fc.grib2")
        self.assertEqual([m.index for m in kept], [63])
        self.assertIn(gd.RESOLVED_TOKEN, logs.output[0])
        self.assertIn("kept #63 (12 bits), dropped #62 (9 bits)", logs.output[0])

    def test_values_beyond_the_packing_error_are_a_conflict(self):
        other = quantize(self.field, 12)
        other[7] += 0.5  # far more than the 9- and 12-bit packing errors
        messages = [
            message(62, SD, quantize(self.field, 12), bits=12),
            message(63, SD, other, bits=9),
        ]
        with self.assertRaises(gd.GribDuplicateConflict) as ctx:
            gd.resolve(messages, "f.grib2")
        text = str(ctx.exception)
        self.assertIn(gd.CONFLICT_TOKEN, text)
        self.assertIn("f.grib2", text)
        self.assertIn("[62, 63]", text)
        self.assertIn("shortName=sd", text)
        self.assertIn("more than the packing error", text)

    def test_different_product_section_is_a_conflict(self):
        messages = [
            message(1, SD, [1, 2], raw=b"a"),
            message(2, SD, [1, 2], raw=b"b", sections=("s1", "s3", "other-s4")),
        ]
        with self.assertRaisesRegex(
            gd.GribDuplicateConflict, "sections 1, 3 or 4 differ"
        ):
            gd.resolve(messages, "f.grib2")

    def test_different_missing_points_are_a_conflict(self):
        messages = [
            message(1, SD, [1, 2], raw=b"a", missing=[False, False]),
            message(2, SD, [1, 2], raw=b"b", missing=[False, True]),
        ]
        with self.assertRaisesRegex(gd.GribDuplicateConflict, "missing points differ"):
            gd.resolve(messages, "f.grib2")

    def test_grib1_duplicates_that_differ_are_a_conflict(self):
        a = message(1, SD, [1, 2], raw=b"a")
        b = message(2, SD, [1, 2], raw=b"b")
        a.edition = b.edition = 1
        with self.assertRaisesRegex(gd.GribDuplicateConflict, "only GRIB2"):
            gd.resolve([a, b], "f.grib2")

    def test_file_order_is_kept(self):
        messages = [
            message(1, SD, [1, 2], raw=b"x"),
            message(2, TWO_T, [1, 2]),
            message(3, SD, [1, 2], raw=b"x"),
        ]
        with self.assertLogs(gd.logger, level="WARNING"):
            kept = gd.resolve(messages, "f.grib2")
        self.assertEqual([m.index for m in kept], [1, 2])


class ShimWiringTest(unittest.TestCase):
    """The shim dedupes every downloaded GRIB and turns a conflict into a job failure."""

    def setUp(self):
        from test_india_store import load_ens_wrapper

        self.wrapper = load_ens_wrapper()

    def test_every_grib_is_deduped_after_download(self):
        calls = []
        with (
            mock.patch.object(
                self.wrapper,
                "download_gcs_file",
                lambda b, src, dst: calls.append(("get", dst.name)),
            ),
            mock.patch.object(
                self.wrapper,
                "dedupe_file",
                lambda p: calls.append(("dedupe", p.name)) or 0,
            ),
            mock.patch.object(
                self.wrapper,
                "_model_config",
                return_value={
                    "weights": "w.ckpt",
                    "ic_timedelta": 6,
                    "ic_streams": ["oper", "wave"],
                },
            ),
        ):
            self.wrapper._download_inputs("20261201T00", "AIFS_ENS_v2", "bucket")
        gribs = [name for op, name in calls if name.endswith(".grib2")]
        self.assertEqual(len(gribs), 8)  # 4 files, each downloaded then deduped
        for i in range(0, 8, 2):
            self.assertEqual(calls[i][0], "get")
            self.assertEqual(calls[i + 1], ("dedupe", calls[i][1]))

    def test_conflict_fails_the_job_with_the_token(self):
        conflict = self.wrapper.GribDuplicateConflict(
            f"{gd.CONFLICT_TOKEN} f.grib2: messages [1, 2] ..."
        )
        with (
            mock.patch.object(self.wrapper, "dedupe_file", side_effect=conflict),
            self.assertLogs(self.wrapper.logger, level="ERROR") as logs,
            self.assertRaises(self.wrapper.click.ClickException),
        ):
            self.wrapper._dedupe_grib(Path("f.grib2"))
        self.assertIn(gd.CONFLICT_TOKEN, logs.output[0])


class AlertContractTest(unittest.TestCase):
    """Both tokens reach the "Ensemble Input Duplicates" alert from the Batch job log."""

    def test_alert_matches_both_tokens_from_batch(self):
        from test_workflow_template_contract import hcl_block

        monitoring = (REPO_ROOT / "terraform/modules/monitoring/main.tf").read_text()
        policy = hcl_block(
            monitoring,
            'resource "google_monitoring_alert_policy" "ensemble_input_duplicates" {',
        )
        self.assertIn("count = var.enable_alerts ? 1 : 0", policy)
        condition = policy.split("filter = <<-EOT\n", 1)[1].split("EOT\n", 1)[0]
        self.assertIn('resource.type="batch.googleapis.com/Job"', condition)
        self.assertNotIn("severity", condition)
        for token in (gd.RESOLVED_TOKEN, gd.CONFLICT_TOKEN):
            with self.subTest(token=token):
                self.assertIn(f'textPayload:"{token}"', condition)
                self.assertIn(token, policy.split("documentation {", 1)[1])


class EccodesFileTest(unittest.TestCase):
    """End to end on real GRIB2 messages; runs where eccodes is installed (the image)."""

    def setUp(self):
        try:
            import eccodes
        except ImportError:
            self.skipTest("eccodes not installed")
        self.eccodes = eccodes
        import tempfile

        self.tmp = Path(tempfile.mkdtemp())

    def tearDown(self):
        import shutil

        shutil.rmtree(self.tmp, ignore_errors=True)

    def grib(self, values, bits, short_name="sd"):
        ec = self.eccodes
        h = ec.codes_grib_new_from_samples("GRIB2")
        try:
            ec.codes_set(h, "shortName", short_name)
            ec.codes_set(h, "bitsPerValue", bits)
            ec.codes_set_values(h, values)
            return ec.codes_get_message(h)
        finally:
            ec.codes_release(h)

    def write(self, *messages):
        path = self.tmp / "20261130180000-0h-oper-fc.grib2"
        path.write_bytes(b"".join(messages))
        return path

    def count(self, path):
        with open(path, "rb") as fh:
            return self.eccodes.codes_count_in_file(fh)

    def sample_values(self):
        h = self.eccodes.codes_grib_new_from_samples("GRIB2")
        n = self.eccodes.codes_get(h, "numberOfValues")
        self.eccodes.codes_release(h)
        return np.linspace(0, 10, n) ** 0.5 * 3.1

    def test_repacked_duplicate_is_dropped_keeping_the_precise_one(self):
        values = self.sample_values()
        t2m = self.grib(values + 250, 16, short_name="2t")
        low, high = self.grib(values, 9), self.grib(values, 12)
        path = self.write(t2m, low, high)
        with self.assertLogs(gd.logger, level="WARNING"):
            self.assertEqual(gd.dedupe_file(path), 1)
        self.assertEqual(path.read_bytes(), t2m + high)

    def test_clean_file_is_left_untouched(self):
        values = self.sample_values()
        data = self.grib(values + 250, 16, short_name="2t") + self.grib(values, 12)
        path = self.write(data)
        self.assertEqual(gd.dedupe_file(path), 0)
        self.assertEqual(path.read_bytes(), data)

    def test_conflicting_duplicate_leaves_the_file_alone(self):
        values = self.sample_values()
        data = self.grib(values, 12) + self.grib(values + 1.0, 12)
        path = self.write(data)
        with self.assertRaises(gd.GribDuplicateConflict):
            gd.dedupe_file(path)
        self.assertEqual(path.read_bytes(), data)
        self.assertEqual(self.count(path), 2)


if __name__ == "__main__":
    unittest.main()
