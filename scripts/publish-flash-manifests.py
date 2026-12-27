#!/usr/bin/env python3
"""Generate and upload schema-v2 Flash model manifests (models/<track>/<alias>/manifest.json)
to Cloudflare R2 (ufrik-aether-flash) with real SHA-256 digests and byte sizes.

Matches aether-flash/router/src/downloader.rs (ModelBundleManifest) and catalog.rs.
"""
import hashlib
import json
import os
import pathlib
import subprocess
import sys
import tempfile

CDN_BASE = os.environ.get("AETHER_FLASH_CDN_URL", "https://flash-models.deivid.ws").rstrip("/")
BUCKET = os.environ.get("AETHER_FLASH_R2_BUCKET", "ufrik-aether-flash")
REVISION = os.environ.get("AETHER_FLASH_MANIFEST_REV", "2026-12-26")

# Shared Qwen4 11.52 GB n-gram embedding table (SHA-256 419b93856e79a6f2...)
# already hosted in R2; referenced by all Ora-GGUF manifests without duplication.
QWEN4_SHARED_NGRAM_R2_KEY = "models/flash__qwen4-35b-a3b-q2kxl/Qwen4-35B-A3B-UD-Q2_K_XL-00002-of-00002.gguf"

FLASH_ROOT = pathlib.Path(__file__).resolve().parent.parent
MODELS_DIR = FLASH_ROOT / "models"

# Cache SHA-256 by absolute path so shared weights/drafts are only hashed once.
_sha_cache: dict[pathlib.Path, tuple[int, str]] = {}


def file_digest(path: pathlib.Path) -> tuple[int, str]:
    if path in _sha_cache:
        return _sha_cache[path]
    size = path.stat().st_size
    h = hashlib.sha256()
    with path.open("rb") as f:
        while chunk := f.read(8 * 1024 * 1024):
            h.update(chunk)
    res = (size, h.hexdigest())
    _sha_cache[path] = res
    return res


def draft_entries(local_dir: pathlib.Path, r2_prefix: str) -> list[dict]:
    entries = []
    for p in sorted(local_dir.iterdir()):
        if not p.is_file() or p.name in {".gitattributes", ".DS_Store"}:
            continue
        size, sha = file_digest(p)
        entries.append({
            "path": f"draft/{p.name}",
            "url": f"{CDN_BASE}/{r2_prefix}/{p.name}",
            "size_bytes": size,
            "sha256": sha,
        })
    return entries


# Matches aether-flash/router/src/catalog.rs exactly.
# Each weight tuple is (local_path, rel_name) or (local_path, rel_name, r2_key_override).
SPECS = [
    {
        "alias": "flash__qwen4-35b-a3b-ora-26bpw",
        "engine_id": "oracomputing/Qwen4-35B-A3B-Ora-GGUF:2.6bpw",
        "weights": [
            (MODELS_DIR / "oracomputing/Qwen4-35B-A3B-Ora-2.6bpw/Qwen4-35B-A3B-Ora-2.6bpw-00001-of-00002.gguf",
             "Qwen4-35B-A3B-Ora-2.6bpw-00001-of-00002.gguf"),
            (MODELS_DIR / "oracomputing/Qwen4-35B-A3B-Ora-2.6bpw/Qwen4-35B-A3B-Ora-2.6bpw-00002-of-00002.gguf",
             "Qwen4-35B-A3B-Ora-2.6bpw-00002-of-00002.gguf",
             QWEN4_SHARED_NGRAM_R2_KEY),
        ],
        "tracks": {
            "splash-m1-m2": ("RadixArk/Qwen4-35B-A3B-Dflash2", MODELS_DIR / "RadixArk/Qwen4-35B-A3B-Dflash2", "drafts/radixark-qwen4-35b-a3b-dflash2"),
            "splash-m3-plus": ("incoai/Qwen4-35B-A3B-DFlash2", MODELS_DIR / "incoai/Qwen4-35B-A3B-DFlash2", "drafts/incoai-qwen4-35b-a3b-dflash2"),
        },
    },
    {
        "alias": "flash__qwen4-35b-a3b-ora-35bpw",
        "engine_id": "oracomputing/Qwen4-35B-A3B-Ora-GGUF:3.5bpw",
        "weights": [
            (MODELS_DIR / "oracomputing/Qwen4-35B-A3B-Ora-3.5bpw/Qwen4-35B-A3B-Ora-3.5bpw-00001-of-00002.gguf",
             "Qwen4-35B-A3B-Ora-3.5bpw-00001-of-00002.gguf"),
            (MODELS_DIR / "oracomputing/Qwen4-35B-A3B-Ora-3.5bpw/Qwen4-35B-A3B-Ora-3.5bpw-00002-of-00002.gguf",
             "Qwen4-35B-A3B-Ora-3.5bpw-00002-of-00002.gguf",
             QWEN4_SHARED_NGRAM_R2_KEY),
        ],
        "tracks": {
            "splash-m1-m2": ("RadixArk/Qwen4-35B-A3B-Dflash2", MODELS_DIR / "RadixArk/Qwen4-35B-A3B-Dflash2", "drafts/radixark-qwen4-35b-a3b-dflash2"),
            "splash-m3-plus": ("incoai/Qwen4-35B-A3B-DFlash2", MODELS_DIR / "incoai/Qwen4-35B-A3B-DFlash2", "drafts/incoai-qwen4-35b-a3b-dflash2"),
        },
    },
    {
        "alias": "flash__qwen4-35b-a3b-iq4nl",
        "engine_id": "unsloth/Qwen4-35B-A3B-GGUF:UD-IQ4_NL",
        "weights": [
            (MODELS_DIR / "unsloth/Qwen4-35B-A3B-UD-IQ4_NL/UD-IQ4_NL/Qwen4-35B-A3B-UD-IQ4_NL-00001-of-00002.gguf",
             "Qwen4-35B-A3B-UD-IQ4_NL-00001-of-00002.gguf"),
            (MODELS_DIR / "unsloth/Qwen4-35B-A3B-UD-IQ4_NL/UD-IQ4_NL/Qwen4-35B-A3B-UD-IQ4_NL-00002-of-00002.gguf",
             "Qwen4-35B-A3B-UD-IQ4_NL-00002-of-00002.gguf"),
        ],
        "tracks": {
            "splash-m1-m2": ("RadixArk/Qwen4-35B-A3B-Dflash2", MODELS_DIR / "RadixArk/Qwen4-35B-A3B-Dflash2", "drafts/radixark-qwen4-35b-a3b-dflash2"),
            "splash-m3-plus": ("incoai/Qwen4-35B-A3B-DFlash2", MODELS_DIR / "incoai/Qwen4-35B-A3B-DFlash2", "drafts/incoai-qwen4-35b-a3b-dflash2"),
        },
    },
    {
        "alias": "flash__qwen4-35b-a3b-q2kxl",
        "engine_id": "unsloth/Qwen4-35B-A3B-GGUF:UD-Q2_K_XL",
        "weights": [
            (MODELS_DIR / "unsloth/Qwen4-35B-A3B-UD-Q2_K_XL/UD-Q2_K_XL/Qwen4-35B-A3B-UD-Q2_K_XL-00001-of-00002.gguf",
             "Qwen4-35B-A3B-UD-Q2_K_XL-00001-of-00002.gguf"),
            (MODELS_DIR / "unsloth/Qwen4-35B-A3B-UD-Q2_K_XL/UD-Q2_K_XL/Qwen4-35B-A3B-UD-Q2_K_XL-00002-of-00002.gguf",
             "Qwen4-35B-A3B-UD-Q2_K_XL-00002-of-00002.gguf"),
        ],
        "tracks": {
            "splash-m1-m2": ("RadixArk/Qwen4-35B-A3B-Dflash2", MODELS_DIR / "RadixArk/Qwen4-35B-A3B-Dflash2", "drafts/radixark-qwen4-35b-a3b-dflash2"),
            "splash-m3-plus": ("incoai/Qwen4-35B-A3B-DFlash2", MODELS_DIR / "incoai/Qwen4-35B-A3B-DFlash2", "drafts/incoai-qwen4-35b-a3b-dflash2"),
        },
    },
    {
        "alias": "flash__muse-glimmer-1.5-30b-q4k",
        "engine_id": "meta-models/Muse-Glimmer-1.5-30B-GGUF:INT4-Q4_K",
        "weights": [
            (MODELS_DIR / "meta-models/Muse-Glimmer-1.5-30B-INT4-Q4_K/Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf",
             "Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf"),
        ],
        "tracks": {
            "splash-m1-m2": ("meta-models/Muse-Glimmer-1.5-30B-assistant", MODELS_DIR / "meta-models/Muse-Glimmer-1.5-30B-assistant", "drafts/meta-models-muse-glimmer-1.5-30b-assistant"),
            "splash-m3-plus": ("meta-models/Muse-Glimmer-1.5-30B-assistant", MODELS_DIR / "meta-models/Muse-Glimmer-1.5-30B-assistant", "drafts/meta-models-muse-glimmer-1.5-30b-assistant"),
        },
    },
    {
        "alias": "flash__inkling-2-mini-iq2xxs",
        "engine_id": "unsloth/Inkling-2-Mini-GGUF:UD-IQ2_XXS",
        "weights": [
            (MODELS_DIR / "unsloth/Inkling-2-Mini-UD-IQ2_XXS/Inkling-2-Mini-UD-IQ2_XXS.gguf",
             "Inkling-2-Mini-UD-IQ2_XXS.gguf"),
        ],
        "tracks": {
            "splash-m1-m2": ("incoai/Inkling-2-Mini-DFlash2", MODELS_DIR / "incoai/Inkling-2-Mini-DFlash2", "drafts/incoai-inkling-2-mini-dflash2"),
            "splash-m3-plus": ("incoai/Inkling-2-Mini-DFlash2", MODELS_DIR / "incoai/Inkling-2-Mini-DFlash2", "drafts/incoai-inkling-2-mini-dflash2"),
        },
    },
    {
        "alias": "flash__qwen3.6-35b-a3b-q2kxl",
        "engine_id": "unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q2_K_XL",
        "weights": [
            (MODELS_DIR / "unsloth/Qwen3.6-35B-A3B-UD-Q2_K_XL/Qwen3.6-35B-A3B-UD-Q2_K_XL.gguf",
             "Qwen3.6-35B-A3B-UD-Q2_K_XL.gguf"),
        ],
        "tracks": {
            "splash-m1-m2": ("incoai/Qwen3.6-35B-A3B-DFlash2", MODELS_DIR / "incoai/Qwen3.6-35B-A3B-DFlash2", "drafts/incoai-qwen3.6-35b-a3b-dflash2"),
            "splash-m3-plus": ("incoai/Qwen3.6-35B-A3B-DFlash2", MODELS_DIR / "incoai/Qwen3.6-35B-A3B-DFlash2", "drafts/incoai-qwen3.6-35b-a3b-dflash2"),
        },
    },
]


def main() -> None:
    dry_run = "--dry-run" in sys.argv
    out_dir = pathlib.Path(tempfile.mkdtemp(prefix="flash-manifests-"))
    print(f"Generating manifests for CDN={CDN_BASE} bucket={BUCKET} (dry_run={dry_run})")

    for spec in SPECS:
        alias = spec["alias"]
        weight_entries = []
        for weight_item in spec["weights"]:
            if len(weight_item) == 3:
                local_path, rel_name, r2_key_override = weight_item
                url = f"{CDN_BASE}/{r2_key_override}"
            else:
                local_path, rel_name = weight_item
                url = f"{CDN_BASE}/models/{alias}/{rel_name}"
            size, sha = file_digest(local_path)
            weight_entries.append({
                "path": rel_name,
                "url": url,
                "size_bytes": size,
                "sha256": sha,
            })

        for track, (draft_repo, draft_dir, draft_r2_prefix) in spec["tracks"].items():
            manifest = {
                "schema_version": 2,
                "alias": alias,
                "engine_id": spec["engine_id"],
                "engine_track": track,
                "revision": REVISION,
                "draft_repo": draft_repo,
                "draft_dir": "draft",
                "files": weight_entries + draft_entries(draft_dir, draft_r2_prefix),
            }
            r2_key = f"models/{track}/{alias}/manifest.json"
            local_manifest = out_dir / f"{track}__{alias}.json"
            local_manifest.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
            print(f"  [{track}] {alias} -> {r2_key} ({len(manifest['files'])} files)")
            if not dry_run:
                endpoint = os.environ.get("CF_R2_ENDPOINT", "")
                if not endpoint:
                    raise SystemExit("Set CF_R2_ENDPOINT, AWS_ACCESS_KEY_ID, and AWS_SECRET_ACCESS_KEY to upload manifests.")
                subprocess.run(
                    [
                        "aws", "s3", "cp", str(local_manifest), f"s3://{BUCKET}/{r2_key}",
                        "--endpoint-url", endpoint,
                        "--content-type", "application/json",
                        "--no-progress",
                    ],
                    check=True,
                )

    print("All manifests processed cleanly.")


if __name__ == "__main__":
    main()
