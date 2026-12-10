#!/usr/bin/env python3
import argparse
import hashlib
import json
import math
import struct
from pathlib import Path


FEATURE_SCHEMA = [
    "world_x/6",
    "world_y/6",
    "world_z/6",
    "normal_x",
    "normal_y",
    "normal_z",
    "view_x",
    "view_y",
    "view_z",
    "albedo_r",
    "albedo_g",
    "albedo_b",
    "roughness",
    "metallic",
    "hard_shadow_visibility",
    "NdotL",
]


def is_sha256(value):
    return isinstance(value, str) and len(value) == 64 and all(
        character in "0123456789abcdef" for character in value
    )


def main():
    parser = argparse.ArgumentParser(description="Convert the trained neural model to an embedded FP16 header")
    parser.add_argument("model", type=Path)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()

    binary = args.model.read_bytes()
    manifest = json.loads(args.manifest.read_text())
    source_hash = hashlib.sha256(binary).hexdigest()
    if manifest.get("weights_sha256") != source_hash:
        raise SystemExit("model manifest hash does not match model.bin")
    if manifest.get("format") != "NRT1" or manifest.get("version") != 1:
        raise SystemExit("unsupported model manifest format")
    if manifest.get("trained") is not True:
        raise SystemExit("untrained models are not accepted")
    if manifest.get("architecture") != [16, 64, 64, 3]:
        raise SystemExit("unexpected model manifest architecture")
    if manifest.get("operators") != ["linear", "relu", "linear", "relu", "linear"]:
        raise SystemExit("unsupported model operators")
    if manifest.get("feature_schema") != FEATURE_SCHEMA:
        raise SystemExit("unsupported trained feature schema")
    if not is_sha256(manifest.get("dataset_sha256")) or not is_sha256(manifest.get("training_script_sha256")):
        raise SystemExit("missing training provenance hash")
    provenance = manifest.get("provenance")
    if not isinstance(provenance, dict) or provenance.get("external_assets") is not False or provenance.get("external_weights") is not False:
        raise SystemExit("unsupported model provenance")
    if any(manifest.get(field, 0) <= 0 for field in ("training_steps", "training_samples", "validation_samples")):
        raise SystemExit("missing training evidence")
    if len(binary) < 20 or binary[:4] != b"NRT1":
        raise SystemExit("unsupported model binary")
    version, inputs, hidden, outputs = struct.unpack_from("<4I", binary, 4)
    if (version, inputs, hidden, outputs) != (1, 16, 64, 3):
        raise SystemExit("unexpected model architecture")
    count = hidden * hidden + 21 * hidden + 3
    if len(binary) != 20 + count * 4:
        raise SystemExit("truncated model binary")
    values = struct.unpack_from(f"<{count}f", binary, 20)
    packed = bytearray()
    for value in values:
        if not math.isfinite(value) or abs(value) >= 65504:
            raise SystemExit("trained weights contain nonfinite or out-of-range values")
        packed.extend(struct.pack("<e", value))
    packed_hash = hashlib.sha256(packed).hexdigest()

    lines = [
        "#pragma once",
        "",
        "#include <stdint.h>",
        "",
        f"static constexpr uint32_t kPSNeuralWeightCount = {count};",
        f"static constexpr uint32_t kPSNeuralHiddenChannels = {hidden};",
        f"static constexpr uint32_t kPSNeuralTrainingSteps = {manifest['training_steps']};",
        f"static constexpr uint32_t kPSNeuralTrainingSamples = {manifest['training_samples']};",
        f"static constexpr uint32_t kPSNeuralValidationSamples = {manifest['validation_samples']};",
        f'static constexpr const char kPSNeuralSourceSHA256[] = "{source_hash}";',
        f'static constexpr const char kPSNeuralPackedSHA256[] = "{packed_hash}";',
        "static constexpr uint16_t kPSNeuralWeights[] = {",
    ]
    for start in range(0, count, 12):
        row = ", ".join(f"0x{struct.unpack_from('<H', packed, index * 2)[0]:04x}" for index in range(start, min(start + 12, count)))
        lines.append(f"   {row},")
    lines.extend(["};", ""])
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text("\n".join(lines))


if __name__ == "__main__":
    main()
