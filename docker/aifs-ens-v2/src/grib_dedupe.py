"""Resolve duplicate GRIB messages in an ECMWF input file before AIFS reads it.

AIFS selects fields by parameter, so a second message for the same parameter,
level and time turns a (2, N) input into (3, N) and inference fails with
"Field <param> has the wrong shape". The 20261201T00 18z oper file had two
snow-depth messages, the same field packed at 12 and at 9 bits.

For each group of messages with the same parameter, level and time:
- byte-identical copies: keep the first;
- the same field packed differently (identical GRIB sections 1, 3 and 4, the
  same missing points, and values within the two packing errors of each
  other): keep the most precise one (most bits per value);
- anything else: refuse the file (GribDuplicateConflict).

Every resolved group is logged at WARNING with RESOLVED_TOKEN, and a conflict
with CONFLICT_TOKEN; both raise the "Ensemble Input Duplicates" alert.
"""

from __future__ import annotations

import logging
import os
from dataclasses import dataclass
from pathlib import Path

import numpy as np

logger = logging.getLogger(__name__)

RESOLVED_TOKEN = "GRIB_DUPLICATES_RESOLVED"
CONFLICT_TOKEN = "GRIB_DUPLICATES_CONFLICT"

# A message's (parameter, level, time).
KEY_NAMES = (
    "shortName",
    "typeOfLevel",
    "level",
    "dataDate",
    "dataTime",
    "stepRange",
    "number",
)
# GRIB2 sections that must match for two messages to be the same field:
# 1 identification (centre, reference time), 3 grid, 4 product (parameter,
# level, step). Section 5 (packing) and the data itself may differ.
SAME_FIELD_SECTIONS = ("md5Section1", "md5Section3", "md5Section4")


class GribDuplicateConflict(ValueError):
    """Duplicate messages that are not the same field."""


@dataclass
class GribMessage:
    index: int  # 1-based position in the file
    key: tuple
    raw: bytes
    edition: int
    sections: tuple  # SAME_FIELD_SECTIONS digests (GRIB2 only)
    bits_per_value: int
    packing_error: float
    # Decoded only when a group's copies are not byte-identical.
    values: np.ndarray | None = None
    missing: np.ndarray | None = None  # bool mask of missing points

    def decoded(self) -> GribMessage:
        if self.values is None:
            self.values, self.missing = _decode(self.raw)
        return self


def _describe(key: tuple) -> str:
    return ", ".join(f"{name}={value}" for name, value in zip(KEY_NAMES, key))


def _same_field_reason(a: GribMessage, b: GribMessage) -> str | None:
    """None if b is a and only the packing differs; otherwise why not."""
    if a.edition != 2 or b.edition != 2:
        return f"GRIB edition {a.edition}/{b.edition}: only GRIB2 repacks are resolved"
    if a.sections != b.sections:
        return "GRIB sections 1, 3 or 4 differ (identification, grid or product)"
    a, b = a.decoded(), b.decoded()
    if a.values.shape != b.values.shape:
        return f"value counts differ ({a.values.size} vs {b.values.size})"
    if not np.array_equal(a.missing, b.missing):
        return "missing points differ"
    present = ~a.missing
    diff = (
        np.abs(a.values[present] - b.values[present]) if present.any() else np.zeros(1)
    )
    tolerance = a.packing_error + b.packing_error
    if diff.max() > tolerance:
        return f"values differ by up to {diff.max():.6g}, more than the packing error {tolerance:.6g}"
    return None


def resolve(messages: list[GribMessage], label: str) -> list[GribMessage]:
    """Return one message per key, in file order; raise on a true conflict."""
    groups: dict[tuple, list[GribMessage]] = {}
    for message in messages:
        groups.setdefault(message.key, []).append(message)

    keep: list[GribMessage] = []
    for key, group in groups.items():
        if len(group) == 1:
            keep.append(group[0])
            continue
        first = group[0]
        if all(m.raw == first.raw for m in group[1:]):
            winner, how = first, "byte-identical copies"
        else:
            for other in group[1:]:
                reason = _same_field_reason(first, other)
                if reason is not None:
                    raise GribDuplicateConflict(
                        f"{CONFLICT_TOKEN} {label}: messages "
                        f"{[m.index for m in group]} share {_describe(key)} but are "
                        f"different fields ({reason}). Refusing to guess which is "
                        f"right; fix the input file."
                    )
            # Most bits wins; ties go to the smaller packing error, then file order.
            winner = min(
                group, key=lambda m: (-m.bits_per_value, m.packing_error, m.index)
            )
            how = "the same field packed differently, kept the most precise"
        dropped = [m for m in group if m is not winner]
        logger.warning(
            "%s %s: %s has %d messages (%s); kept #%d (%d bits), dropped %s",
            RESOLVED_TOKEN,
            label,
            _describe(key),
            len(group),
            how,
            winner.index,
            winner.bits_per_value,
            ", ".join(f"#{m.index} ({m.bits_per_value} bits)" for m in dropped),
        )
        keep.append(winner)
    keep.sort(key=lambda m: m.index)
    return keep


def _decode(raw: bytes) -> tuple[np.ndarray, np.ndarray]:
    import eccodes

    handle = eccodes.codes_new_from_message(raw)
    try:
        values = eccodes.codes_get_values(handle)
        if eccodes.codes_get(handle, "bitmapPresent"):
            missing = values == eccodes.codes_get(handle, "missingValue")
        else:
            missing = np.zeros(values.shape, dtype=bool)
    finally:
        eccodes.codes_release(handle)
    return values, missing


def read_messages(path: Path) -> list[GribMessage]:
    """Read keys and raw bytes; values are decoded later, only if needed."""
    import eccodes  # in the aifs-ens-v2 image (via earthkit-data); imported late for tests

    messages = []
    with open(path, "rb") as fh:
        index = 0
        while (handle := eccodes.codes_grib_new_from_file(fh)) is not None:
            index += 1
            try:
                key = []
                for name in KEY_NAMES:
                    try:
                        key.append(eccodes.codes_get(handle, name, str))
                    except eccodes.KeyValueNotFoundError:
                        key.append("")
                edition = eccodes.codes_get(handle, "edition")
                sections = (
                    tuple(eccodes.codes_get(handle, s) for s in SAME_FIELD_SECTIONS)
                    if edition == 2
                    else ()
                )
                messages.append(
                    GribMessage(
                        index=index,
                        key=tuple(key),
                        raw=eccodes.codes_get_message(handle),
                        edition=edition,
                        sections=sections,
                        bits_per_value=eccodes.codes_get(handle, "bitsPerValue"),
                        packing_error=float(eccodes.codes_get(handle, "packingError")),
                    )
                )
            finally:
                eccodes.codes_release(handle)
    return messages


def dedupe_file(path: Path) -> int:
    """Rewrite path in place without duplicates; return how many were dropped."""
    path = Path(path)
    messages = read_messages(path)
    keep = resolve(messages, path.name)
    dropped = len(messages) - len(keep)
    if dropped:
        tmp = path.with_name(path.name + ".dedupe-tmp")
        with open(tmp, "wb") as fh:
            fh.writelines(message.raw for message in keep)
        os.replace(tmp, path)
    return dropped
