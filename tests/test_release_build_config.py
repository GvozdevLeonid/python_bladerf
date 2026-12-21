import ast
import os
from pathlib import Path
import runpy
import shlex
import subprocess
import sys

import pytest
import setuptools

from python_bladerf._build_identity import (
    include_dirs_from_flags,
    wrapper_source_identity,
)


REPO_ROOT = Path(__file__).resolve().parents[1]


def test_extensions_track_vendored_stream_layout_header():
    setup_path = REPO_ROOT / 'setup.py'
    tree = ast.parse(setup_path.read_text(encoding='utf-8'))
    pxd_depends = next(
        ast.literal_eval(node.value)
        for node in tree.body
        if isinstance(node, ast.Assign)
        and any(isinstance(target, ast.Name) and target.id == 'PXD_DEPENDS'
                for target in node.targets)
    )

    stream_header = 'python_bladerf/pylibbladerf/bladerf_stream.h'
    assert stream_header in pxd_depends
    assert (REPO_ROOT / stream_header).is_file()

    extension_depends = next(
        node.value
        for node in tree.body
        if isinstance(node, ast.Assign)
        and any(isinstance(target, ast.Name) and
                target.id == 'EXTENSION_DEPENDS'
                for target in node.targets)
    )
    assert any(
        isinstance(item, ast.Starred) and
        isinstance(item.value, ast.Name) and
        item.value.id == 'PXD_DEPENDS'
        for item in extension_depends.elts
    )

    setup_call = next(
        node for node in ast.walk(tree)
        if isinstance(node, ast.Call)
        and isinstance(node.func, ast.Name)
        and node.func.id == 'setup'
    )
    ext_modules = next(
        keyword.value for keyword in setup_call.keywords
        if keyword.arg == 'ext_modules'
    )
    assert all(
        any(keyword.arg == 'depends' and isinstance(keyword.value, ast.Name)
            and keyword.value.id == 'EXTENSION_DEPENDS'
            for keyword in extension.keywords)
        for extension in ext_modules.elts
        if isinstance(extension, ast.Call)
    )


def test_wrapper_identity_tracks_external_libbladerf_header_contents(tmp_path):
    header = tmp_path / 'libbladeRF.h'
    header.write_text('enum bladerf_test { OLD_ABI = 1 };\n', encoding='utf-8')
    before = wrapper_source_identity((header,))
    header.write_text('enum bladerf_test { NEW_ABI = 2 };\n', encoding='utf-8')

    assert wrapper_source_identity((header,)) != before


@pytest.mark.parametrize(
    ('flags', 'expected'),
    [
        ('-I/tmp/bladerf-include', ('/tmp/bladerf-include',)),
        ('-I /tmp/bladerf-include', ('/tmp/bladerf-include',)),
        ('-isystem /tmp/bladerf-system-include',
         ('/tmp/bladerf-system-include',)),
        ('-iquote /tmp/bladerf-quote-include',
         ('/tmp/bladerf-quote-include',)),
    ],
)
def test_include_dir_parser_handles_separate_and_system_flags(flags, expected):
    assert include_dirs_from_flags(flags) == expected


def test_wrapper_identity_tracks_header_from_separate_include_flag(
        tmp_path, monkeypatch):
    header = tmp_path / 'libbladeRF.h'
    header.write_text('enum bladerf_test { OLD_ABI = 1 };\n', encoding='utf-8')
    monkeypatch.setenv('PYTHON_BLADERF_CFLAGS', f'-I {tmp_path}')
    before = wrapper_source_identity()
    header.write_text('enum bladerf_test { NEW_ABI = 2 };\n', encoding='utf-8')

    assert wrapper_source_identity() != before


def test_setup_tracks_headers_from_separate_include_flag(tmp_path, monkeypatch):
    headers = ('libbladeRF.h', 'bladeRF2.h')
    for name in headers:
        (tmp_path / name).write_text('/* selected header */\n', encoding='utf-8')

    captured = {}
    monkeypatch.setattr(
        setuptools, 'setup', lambda **kwargs: captured.update(kwargs))
    monkeypatch.setenv('PYTHON_BLADERF_CFLAGS', f'-I {tmp_path}')
    monkeypatch.setenv('PYTHON_BLADERF_LDFLAGS', '-L/tmp/selected-lib -lbladeRF')
    runpy.run_path(str(REPO_ROOT / 'setup.py'), run_name='include_flag_probe')

    for extension in captured['ext_modules']:
        assert str(tmp_path) in extension.include_dirs
        assert all(str(tmp_path / name) in extension.depends for name in headers)


def test_setup_embeds_identity_for_selected_libbladerf_headers():
    setup_path = REPO_ROOT / 'setup.py'
    tree = ast.parse(setup_path.read_text(encoding='utf-8'))
    identity_calls = [
        node for node in ast.walk(tree)
        if isinstance(node, ast.Call)
        and isinstance(node.func, ast.Name)
        and node.func.id == 'wrapper_source_identity'
    ]

    assert any(
        node.args and isinstance(node.args[0], ast.Call)
        and isinstance(node.args[0].func, ast.Name)
        and node.args[0].func.id == 'tuple'
        for node in identity_calls
    )


def test_selected_libbladerf_paths_precede_ambient_paths(monkeypatch):
    # Distutils places CFLAGS/CXXFLAGS before Extension.include_dirs and
    # LDFLAGS before extra_link_args. The selected library paths therefore
    # have to lead inherited flags or an old system install can win.
    monkeypatch.setattr(setuptools, 'setup', lambda **kwargs: None)
    monkeypatch.setenv('PYTHON_BLADERF_RELEASE_BUILD', '1')
    monkeypatch.setenv('PYTHON_BLADERF_CFLAGS', '-I/tmp/selected-include')
    monkeypatch.setenv(
        'PYTHON_BLADERF_LDFLAGS', '-L/tmp/selected-lib -lbladeRF')
    monkeypatch.setenv(
        'CFLAGS', '-iquote /tmp/old-quoted-header -I/tmp/old-c-header -O2')
    monkeypatch.setenv('CXXFLAGS', '-I/tmp/old-cxx-header -g')
    monkeypatch.setenv('LDFLAGS', '-L/tmp/old-lib')

    runpy.run_path(str(REPO_ROOT / 'setup.py'), run_name='release_config_probe')

    assert os.environ['CFLAGS'].startswith(
        '-iquote /tmp/selected-include -I/tmp/selected-include ')
    assert os.environ['CXXFLAGS'].startswith(
        '-iquote /tmp/selected-include -I/tmp/selected-include ')
    assert os.environ['CPPFLAGS'].startswith(
        '-iquote /tmp/selected-include -I/tmp/selected-include ')
    assert os.environ['LDFLAGS'].startswith('-L/tmp/selected-lib ')


def test_selected_header_path_preserves_default_cxx_flags(monkeypatch):
    monkeypatch.setattr(setuptools, 'setup', lambda **kwargs: None)
    monkeypatch.setenv('PYTHON_BLADERF_RELEASE_BUILD', '1')
    monkeypatch.setenv('PYTHON_BLADERF_CFLAGS', '-I/tmp/selected-include')
    monkeypatch.setenv(
        'PYTHON_BLADERF_LDFLAGS', '-L/tmp/selected-lib -lbladeRF')
    monkeypatch.setenv('CFLAGS', '-O2')
    monkeypatch.delenv('CXXFLAGS', raising=False)
    monkeypatch.setenv('CPPFLAGS', '-I/tmp/old-cpp-header')
    monkeypatch.delenv('LDFLAGS', raising=False)

    runpy.run_path(str(REPO_ROOT / 'setup.py'), run_name='release_config_probe')

    # Leaving CXXFLAGS unset lets distutils retain Python's configured C++
    # defaults; CPPFLAGS still places the selected header ahead of inherited
    # preprocessor include paths.
    assert 'CXXFLAGS' not in os.environ
    assert os.environ['CPPFLAGS'].startswith(
        '-iquote /tmp/selected-include -I/tmp/selected-include ')


def test_selected_library_search_path_preserves_spaces(tmp_path, monkeypatch):
    monkeypatch.setattr(setuptools, 'setup', lambda **kwargs: None)
    monkeypatch.setenv('PYTHON_BLADERF_RELEASE_BUILD', '1')
    monkeypatch.setenv('PYTHON_BLADERF_CFLAGS', '-I/tmp/selected-include')
    monkeypatch.setenv(
        'PYTHON_BLADERF_LDFLAGS', f'-L "{tmp_path}" -lbladeRF')
    monkeypatch.setenv('LDFLAGS', '-L/tmp/old-lib')

    runpy.run_path(str(REPO_ROOT / 'setup.py'), run_name='library_path_probe')

    assert shlex.split(os.environ['LDFLAGS'])[:3] == [
        '-L', str(tmp_path), '-L/tmp/old-lib']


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
