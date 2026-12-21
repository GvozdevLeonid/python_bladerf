"""Fingerprint the source inputs that produce the Cython extensions."""
from __future__ import annotations

import hashlib
import os
import shlex
import subprocess
import sys
from pathlib import Path
from tempfile import NamedTemporaryFile


ROOT = Path(__file__).resolve().parent.parent
PACKAGE = ROOT / "python_bladerf"
# Cython writes generated .c/.cpp files beside the .pyx inputs. They are
# outputs, not source inputs, and would make the fingerprint change after a
# successful build if included here.
SOURCE_SUFFIXES = {".pyx", ".pxd", ".pxi", ".h", ".hpp"}
BUILD_IDENTITY_PXI = ROOT / "build" / "wrapper_build_identity.pxi"


def include_dirs_from_flags(flags: str) -> tuple[str, ...]:
    """Extract include directories from common compiler flag spellings."""
    tokens = shlex.split(flags)
    directories: list[str] = []
    i = 0
    while i < len(tokens):
        token = tokens[i]
        if token in {"-I", "-isystem", "-iquote"} and i + 1 < len(tokens):
            directories.append(tokens[i + 1])
            i += 2
            continue
        if token.startswith("-I") and len(token) > 2:
            directories.append(token[2:])
        elif token.startswith("-isystem") and len(token) > len("-isystem"):
            directories.append(token[len("-isystem"):])
        elif token.startswith("-iquote") and len(token) > len("-iquote"):
            directories.append(token[len("-iquote"):])
        i += 1
    return tuple(directories)


def _libbladerf_header_inputs() -> tuple[Path, ...]:
    """Resolve the libbladeRF headers selected by setup.py, when available."""
    include_dirs: list[Path] = []
    explicit_cflags = os.environ.get("PYTHON_BLADERF_CFLAGS")
    if explicit_cflags:
        include_dirs = [Path(directory)
                        for directory in include_dirs_from_flags(explicit_cflags)]
    elif sys.platform == "android":
        configured = os.environ.get("PYTHON_BLADERF_LIBBLADERF_H_PATH")
        if configured:
            include_dirs = [Path(configured)]
    elif sys.platform.startswith("win"):
        include_dirs = [Path(os.environ.get(
            "PYTHON_BLADERF_INCLUDE_PATH",
            r"C:\Program Files\BladeRF\include"))]
    else:
        local_include = ROOT.parent / "bladerf" / "host" / "libraries" / "libbladeRF" / "include"
        local_library = ROOT.parent / "bladerf" / "host" / "build" / "output" / "libbladeRF.so"
        if local_include.joinpath("libbladeRF.h").is_file() and local_library.is_file():
            include_dirs = [local_include]
        else:
            try:
                cflags = subprocess.check_output(
                    ["pkg-config", "--cflags", "libbladeRF"],
                    text=True, stderr=subprocess.DEVNULL,
                )
                include_dirs = [Path(directory)
                                for directory in include_dirs_from_flags(cflags)]
            except (OSError, subprocess.CalledProcessError):
                pass

    return tuple(
        include_dir / header
        for include_dir in include_dirs
        for header in ("libbladeRF.h", "bladeRF2.h")
        if (include_dir / header).is_file()
    )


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


def wrapper_source_identity(
        libbladerf_headers: tuple[Path, ...] | None = None) -> str:
    """Return a stable digest for wrapper build scripts and native inputs."""
    digest = hashlib.sha256()
    inputs = [(source.relative_to(ROOT).as_posix(), source)
              for source in wrapper_source_inputs()]
    headers = (_libbladerf_header_inputs() if libbladerf_headers is None
               else libbladerf_headers)
    inputs.extend(
        (f"libbladeRF-header:{index}:{header.name}", header)
        for index, header in enumerate(headers)
    )
    for label, source in inputs:
        relative = label.encode("utf-8")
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
