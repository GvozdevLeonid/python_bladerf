import os
from pathlib import Path
import subprocess
import sys

import pytest


REPO_ROOT = Path(__file__).resolve().parents[1]


@pytest.mark.parametrize(
    'runtime_path_flags',
    [
        '-Wl,-rpath,/tmp/bladerf-dev',
        '-Wl,-R,/tmp/bladerf-dev',
        '-Wl,-rpath=/tmp/bladerf-dev',
    ],
)
def test_release_build_rejects_runtime_paths_in_explicit_link_flags(
    runtime_path_flags,
):
    env = os.environ.copy()
    env['PYTHON_BLADERF_RELEASE_BUILD'] = '1'
    env['PYTHON_BLADERF_CFLAGS'] = '-I/tmp/bladerf-include'
    env['PYTHON_BLADERF_LDFLAGS'] = f'-L/tmp/bladerf-lib -lbladeRF {runtime_path_flags}'
    env.pop('LDFLAGS', None)

    result = subprocess.run(
        [sys.executable, 'setup.py', '--name'],
        cwd=REPO_ROOT,
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )

    assert result.returncode != 0
    assert 'forbids runtime library search paths' in result.stderr


def test_release_build_rejects_runtime_paths_in_ambient_ldflags():
    env = os.environ.copy()
    env['PYTHON_BLADERF_RELEASE_BUILD'] = '1'
    env['PYTHON_BLADERF_CFLAGS'] = '-I/tmp/bladerf-include'
    env['PYTHON_BLADERF_LDFLAGS'] = '-L/tmp/bladerf-lib -lbladeRF'
    env['LDFLAGS'] = '-Wl,-rpath,/tmp/bladerf-dev'

    result = subprocess.run(
        [sys.executable, 'setup.py', '--name'],
        cwd=REPO_ROOT,
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )

    assert result.returncode != 0
    assert 'forbids runtime library search paths' in result.stderr
