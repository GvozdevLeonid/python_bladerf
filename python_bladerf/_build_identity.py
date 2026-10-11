"""Fingerprint the source inputs that produce the Cython extensions."""
from __future__ import annotations

import hashlib
import os
from pathlib import Path
from tempfile import NamedTemporaryFile


ROOT = Path(__file__).resolve().parent.parent
PACKAGE = ROOT / "python_bladerf"
# Cython writes generated .c/.cpp files beside the .pyx inputs. They are
# outputs, not source inputs, and would make the fingerprint change after a
# successful build if included here.
SOURCE_SUFFIXES = {".pyx", ".pxd", ".pxi", ".h", ".hpp"}
BUILD_IDENTITY_PXI = ROOT / "build" / "wrapper_build_identity.pxi"


def wrapper_source_inputs() -> tuple[Path, ...]:
    """Return every source whose change alters an embedded extension ID."""
    paths = [ROOT / "setup.py", *(
        path for path in PACKAGE.rglob("*")
        if path.is_file() and path.suffix in SOURCE_SUFFIXES
    ), Path(__file__).resolve()]
    return tuple(sorted(
        set(paths),
        key=lambda item: item.relative_to(ROOT).as_posix(),
    ))


def wrapper_source_identity() -> str:
    """Return a stable digest for wrapper build scripts and native inputs."""
    digest = hashlib.sha256()
    for source in wrapper_source_inputs():
        relative = source.relative_to(ROOT).as_posix().encode("utf-8")
        digest.update(len(relative).to_bytes(4, "big"))
        digest.update(relative)
        contents = source.read_bytes()
        digest.update(len(contents).to_bytes(8, "big"))
        digest.update(contents)
    return digest.hexdigest()


def write_wrapper_build_identity(identity: str | None = None) -> Path:
    """Refresh the Cython include that invalidates all four extensions."""
    if identity is None:
        identity = wrapper_source_identity()
    contents = f'DEF WRAPPER_SOURCE_ID = "{identity}"\n'
    BUILD_IDENTITY_PXI.parent.mkdir(parents=True, exist_ok=True)
    if (BUILD_IDENTITY_PXI.exists() and
            BUILD_IDENTITY_PXI.read_text(encoding="utf-8") == contents):
        return BUILD_IDENTITY_PXI

    with NamedTemporaryFile(
            mode="w", encoding="utf-8", dir=BUILD_IDENTITY_PXI.parent,
            prefix="wrapper_build_identity.", delete=False) as temporary:
        temporary.write(contents)
        temporary_path = Path(temporary.name)
    os.replace(temporary_path, BUILD_IDENTITY_PXI)
    return BUILD_IDENTITY_PXI
