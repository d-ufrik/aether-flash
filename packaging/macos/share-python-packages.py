#!/usr/bin/env python3
"""Share identical bundled Splash Python dependencies when safe.

Splash engine trees stay separate. The exact Python interpreter/stdlib tree is
shared only after byte-for-byte comparison; site-packages are shared only when
pinned requirements, Python ABI, package inventory and package bytes match,
allowing track-local wheel RECORD metadata differences. Any mismatch keeps the
affected runtime components separate.
"""

from __future__ import annotations

import filecmp
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path


TRACKS = ("splash-m1-m2", "splash-m3-plus")
IMPORT_CHECK = (
    "import cryptography, huggingface_hub, jsonschema, numpy, PIL, pypdfium2, "
    "safetensors, tokenizers, transformers; "
    "print(numpy.__version__, transformers.__version__)"
)


def python_version(python: Path) -> tuple[int, int, int]:
    output = subprocess.check_output(
        [str(python), "-I", "-c", "import sys; print(*sys.version_info[:3])"],
        text=True,
        env={"PATH": "/usr/bin:/bin", "PYTHONNOUSERSITE": "1"},
    )
    return tuple(map(int, output.split()))


def package_files(root: Path) -> dict[str, Path]:
    return {
        path.relative_to(root).as_posix(): path
        for path in root.rglob("*")
        if path.is_file() or path.is_symlink()
    }


def identical_except_records(left: Path, right: Path) -> tuple[bool, list[str]]:
    left_files = package_files(left)
    right_files = package_files(right)
    if left_files.keys() != right_files.keys():
        return False, []
    differences: list[str] = []
    for rel in sorted(left_files):
        a, b = left_files[rel], right_files[rel]
        if a.is_symlink() or b.is_symlink():
            equal = a.is_symlink() and b.is_symlink() and os.readlink(a) == os.readlink(b)
        else:
            equal = filecmp.cmp(a, b, shallow=False)
        if not equal:
            if rel.endswith(".dist-info/RECORD"):
                differences.append(rel)
            else:
                return False, []
    return True, differences


def check_python(python: Path) -> None:
    env = {
        "PATH": "/usr/bin:/bin",
        "PYTHONNOUSERSITE": "1",
        "PIP_CONFIG_FILE": os.devnull,
        "PIP_CACHE_DIR": "/private/tmp/aether-flash-pip-cache",
    }
    for args in (
        [str(python), "-I", "-c", IMPORT_CHECK],
        [str(python), "-I", "-m", "pip", "check"],
    ):
        subprocess.run(args, check=True, env=env, stdout=subprocess.DEVNULL)


def check_runtime_imports(python: Path) -> None:
    env = {"PATH": "/usr/bin:/bin", "PYTHONNOUSERSITE": "1", "PYTHONDONTWRITEBYTECODE": "1"}
    subprocess.run(
        [str(python), "-I", "-B", "-c", IMPORT_CHECK],
        check=True,
        env=env,
        stdout=subprocess.DEVNULL,
    )


def trim_runtime_auxiliaries(roots: list[Path]) -> int:
    """Remove non-runtime bytecode, test fixtures and pip from shipped Python."""
    candidates: set[Path] = set()
    for root in roots:
        if not root.is_dir():
            continue
        candidates.update(path for path in root.rglob("__pycache__") if path.is_dir())
        candidates.update(
            path
            for path in root.rglob("*")
            if path.is_dir() and path.name in {"test", "tests"}
        )
        candidates.update(
            path
            for path in root.iterdir()
            if path.name == "pip" or (path.name.startswith("pip-") and path.name.endswith(".dist-info"))
        )
    removed = 0
    for path in sorted(candidates, key=lambda item: len(item.parts), reverse=True):
        if not path.exists():
            continue
        removed += sum(file.stat().st_size for file in path.rglob("*") if file.is_file())
        shutil.rmtree(path)
    return removed


def share_identical_python_runtime(
    roots: dict[str, Path], engines: Path, abi: str, site_packages: Path
) -> int:
    """Share a byte-identical interpreter/stdlib after site-packages sharing."""
    python_dirs = {track: roots[track] / "python" for track in TRACKS}
    same_tree, _ = identical_except_records(python_dirs[TRACKS[0]], python_dirs[TRACKS[1]])
    if not same_tree:
        print("Keeping separate Python interpreters: runtime trees differ")
        return 0

    shared = engines / "python-runtime"
    duplicate_bytes = sum(
        path.stat().st_size
        for path in python_dirs[TRACKS[1]].rglob("*")
        if path.is_file() and not path.is_symlink()
    )
    shutil.move(str(python_dirs[TRACKS[0]]), str(shared))
    shared_site = shared / "lib" / abi / "site-packages"
    shared_site.unlink()
    shared_site.symlink_to(os.path.relpath(site_packages, shared_site.parent))

    for track in TRACKS:
        path = python_dirs[track]
        if path.exists():
            shutil.rmtree(path)
        path.symlink_to(os.path.relpath(shared, path.parent))
    if python_dirs[TRACKS[0]].resolve() != python_dirs[TRACKS[1]].resolve():
        raise RuntimeError("shared Python interpreter links do not resolve to one directory")
    return duplicate_bytes


def main() -> int:
    if len(sys.argv) != 2:
        print(f"usage: {Path(sys.argv[0]).name} APP/Contents/Resources", file=sys.stderr)
        return 2
    engines = Path(sys.argv[1]) / "engines"
    roots = {track: engines / track for track in TRACKS}
    pythons = {track: roots[track] / "python/bin/python3" for track in TRACKS}
    versions = {track: python_version(path) for track, path in pythons.items()}
    abi = f"python{versions[TRACKS[0]][0]}.{versions[TRACKS[0]][1]}"
    sites = {
        track: roots[track] / "python/lib" / abi / "site-packages"
        for track in TRACKS
    }
    requirements = {track: roots[track] / "install/requirements.txt" for track in TRACKS}
    metadata_path = engines / "python-sharing.json"

    reasons = []
    if len(set(versions.values())) != 1:
        reasons.append("Python ABIs differ")
    if requirements[TRACKS[0]].read_bytes() != requirements[TRACKS[1]].read_bytes():
        reasons.append("Splash requirements differ")
    same_tree, record_differences = identical_except_records(
        sites[TRACKS[0]], sites[TRACKS[1]]
    )
    if not same_tree:
        reasons.append("site-packages contain non-RECORD differences")

    if reasons:
        for python in pythons.values():
            check_python(python)
        removed_bytes = trim_runtime_auxiliaries(list(sites.values()))
        for python in pythons.values():
            check_runtime_imports(python)
        metadata = {
            "schema_version": 1,
            "mode": "separate",
            "python_versions": {k: ".".join(map(str, v)) for k, v in versions.items()},
            "reason": "; ".join(reasons),
            "runtime_auxiliaries_removed_bytes": removed_bytes,
        }
        metadata_path.write_text(json.dumps(metadata, indent=2) + "\n")
        print(f"Keeping Splash Python trees separate: {metadata['reason']}")
        return 0

    common = engines / "python-shared/lib" / abi / "site-packages"
    common.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(sites[TRACKS[0]], common, symlinks=True)
    duplicate_bytes = sum(
        path.stat().st_size for path in sites[TRACKS[1]].rglob("*") if path.is_file()
    ) - sum(
        path.stat().st_size
        for path in sites[TRACKS[1]].rglob("*")
        if path.is_file() and path.as_posix().endswith(".dist-info/RECORD")
    )
    for track, site in sites.items():
        shutil.rmtree(site)
        site.symlink_to(os.path.relpath(common, site.parent))

        for python in pythons.values():
            check_python(python)
    if sites[TRACKS[0]].resolve() != sites[TRACKS[1]].resolve():
        raise RuntimeError("shared site-packages links do not resolve to one directory")
    removed_bytes = trim_runtime_auxiliaries([common])
    for python in pythons.values():
        check_runtime_imports(python)
    shared_runtime_bytes = share_identical_python_runtime(roots, engines, abi, common)
    for track in TRACKS:
        pythons[track] = roots[track] / "python/bin/python3"
        check_runtime_imports(pythons[track])

    metadata = {
        "schema_version": 1,
        "mode": "shared",
        "python_version": ".".join(map(str, versions[TRACKS[0]])),
        "tracks": list(TRACKS),
        "record_files_differing_before_share": record_differences,
        "logical_duplicate_bytes_removed": duplicate_bytes,
        "runtime_imports_after_trim": "passed for both tracks",
        "pip_check_before_trim": "passed for both tracks",
        "runtime_auxiliaries_removed_bytes": removed_bytes,
        "python_runtime_mode": "shared" if shared_runtime_bytes else "separate",
        "duplicate_python_runtime_bytes_shared": shared_runtime_bytes,
    }
    metadata_path.write_text(json.dumps(metadata, indent=2) + "\n")
    print(
        "Shared Splash Python site-packages: "
        f"{duplicate_bytes:,} logical duplicate bytes shared; "
        f"{removed_bytes:,} runtime auxiliary bytes removed; "
        f"{shared_runtime_bytes:,} duplicate interpreter bytes shared; "
        "both tracks passed imports and pip check"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
