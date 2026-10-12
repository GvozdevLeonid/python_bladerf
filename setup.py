import subprocess  # noqa I001
import sys
from os import environ, getenv, path
from pathlib import Path
from shlex import quote as shlex_quote
from shlex import split as shlex_split

import numpy
from setuptools import Extension, find_packages, setup
from setuptools.command.install import install
from setuptools.command.build_ext import build_ext
from Cython.Build import cythonize
from python_bladerf._build_identity import (
    include_dirs_from_flags,
    wrapper_source_identity,
    wrapper_source_inputs,
    write_wrapper_build_identity,
)

INSTALL_REQUIRES = ['Cython>=3.1.0,<3.2.1', 'numpy']
SETUP_REQUIRES = ['Cython>=3.1.0,<3.2.1', 'numpy']
libbladerf_h_paths = []
libbladerf_link_args = []

# The .pxd files carry the layout of PyBladerfDevice and the libbladeRF
# declarations. Without them in depends, editing a .pxd leaves the modules that
# cimport it compiled against the old struct layout, which shows up at import
# time as "PyBladerfDevice size changed, may indicate binary incompatibility"
# and then as a segfault.
PXD_DEPENDS = [
    'python_bladerf/pylibbladerf/pybladerf.pxd',
    'python_bladerf/pylibbladerf/cbladerf.pxd',
    # cbladerf.pxd imports this vendored header through `cdef extern from`;
    # changing its C struct layout must force every dependent extension to
    # recompile, just like changing either pxd declaration.
    'python_bladerf/pylibbladerf/bladerf_stream.h',
]


def _runtime_path_flags(flags: str) -> list[str]:
    """Return linker arguments that embed a runtime library search path."""
    runtime_path_flags = []
    for flag in shlex_split(flags):
        options = flag[4:].split(',') if flag.startswith('-Wl,') else [flag]
        for option in options:
            if (option in {'-rpath', '-R', '--rpath'} or
                    option.startswith(('-rpath=', '--rpath=')) or
                    (option.startswith('-R') and len(option) > 2)):
                runtime_path_flags.append(flag)
                break
    return runtime_path_flags


def _library_search_flags(flags: str) -> str:
    """Return quoted linker search options while preserving their order."""
    tokens = shlex_split(flags)
    search_flags = []
    i = 0
    while i < len(tokens):
        token = tokens[i]
        if token == '-L' and i + 1 < len(tokens):
            search_flags.extend((token, tokens[i + 1]))
            i += 2
            continue
        if token.startswith('-L') and len(token) > 2:
            search_flags.append(token)
        i += 1
    return ' '.join(shlex_quote(flag) for flag in search_flags)

PLATFORM = sys.platform

if getenv('LIBLINK'):
    PLATFORM = 'android'

if PLATFORM != 'android':
    if getenv('PYTHON_BLADERF_RELEASE_BUILD') == '1':
        missing_flags = [
            name for name in ('PYTHON_BLADERF_CFLAGS', 'PYTHON_BLADERF_LDFLAGS')
            if not getenv(name)
        ]
        if missing_flags:
            raise RuntimeError(
                'PYTHON_BLADERF_RELEASE_BUILD=1 requires explicit '
                + ' and '.join(missing_flags)
                + '; provide the matching libbladeRF headers and link flags '
                'without a development RUNPATH'
            )

    cflags = environ.get('CFLAGS', '')
    cxxflags = environ.get('CXXFLAGS')
    cppflags = environ.get('CPPFLAGS', '')
    ldflags = environ.get('LDFLAGS', '')
    new_cflags = ''
    new_ldflags = ''

    if PLATFORM in {'linux', 'darwin'}:
        # In the local multi-repository checkout, always build the wrapper
        # against the sibling bladeRF fork. pkg-config commonly points at an
        # older system install, which can silently produce an extension with
        # missing symbols or mismatched event enums. Explicit environment
        # overrides must provide both halves of a matched pair.
        local_bladerf_root = path.abspath(
            path.join(path.dirname(__file__), '..', 'bladerf'))
        local_bladerf_include = path.join(
            local_bladerf_root, 'host', 'libraries', 'libbladeRF', 'include')
        local_bladerf_lib = path.join(
            local_bladerf_root, 'host', 'build', 'output')
        local_bladerf_checkout = path.isfile(
            path.join(local_bladerf_include, 'libbladeRF.h'))
        local_bladerf_available = path.isfile(
            path.join(local_bladerf_lib, 'libbladeRF.so'))
        explicit_cflags = environ.get('PYTHON_BLADERF_CFLAGS')
        explicit_ldflags = environ.get('PYTHON_BLADERF_LDFLAGS')
        have_explicit_cflags = bool(explicit_cflags)
        have_explicit_ldflags = bool(explicit_ldflags)

        if have_explicit_cflags != have_explicit_ldflags:
            raise RuntimeError(
                'PYTHON_BLADERF_CFLAGS and PYTHON_BLADERF_LDFLAGS must be '
                'set together; a partial override can mix headers and '
                'libraries from different bladeRF builds'
            )

        if (not have_explicit_cflags and local_bladerf_checkout and
                not local_bladerf_available):
            raise RuntimeError(
                'A sibling bladeRF source checkout is present, but its '
                'host/build/output/libbladeRF.so is missing. Build that '
                'library first or provide a matching explicit CFLAGS/LDFLAGS '
                'pair; refusing to fall back silently to pkg-config'
            )

        if have_explicit_cflags:
            new_cflags = explicit_cflags or ''
            new_ldflags = explicit_ldflags or ''
            libbladerf_h_paths = list(include_dirs_from_flags(new_cflags))
        else:
            if local_bladerf_available:
                new_cflags = f'-I{local_bladerf_include}'
                libbladerf_h_paths = [local_bladerf_include]
            else:
                try:
                    new_cflags = subprocess.check_output(
                        ['pkg-config', '--cflags', 'libbladeRF']).decode(
                            'utf-8').strip()
                    libbladerf_h_paths = list(
                        include_dirs_from_flags(new_cflags))
                except Exception:
                    raise RuntimeError(
                        'Unable to run pkg-config. Set cflags manually '
                        'export PYTHON_BLADERF_CFLAGS=') from None

        if not have_explicit_cflags:
            if local_bladerf_available:
                new_ldflags = (
                    f'-L{local_bladerf_lib} -lbladeRF '
                    f'-Wl,-rpath,{local_bladerf_lib}')
            else:
                try:
                    # CFLAGS and LDFLAGS always come from the same pkg-config
                    # package when building outside the sibling checkout.
                    new_ldflags = subprocess.check_output(
                        ['pkg-config', '--libs', 'libbladeRF']).decode(
                            'utf-8').strip()
                except Exception:
                    raise RuntimeError(
                        'Unable to run pkg-config. Set libs manually '
                        'export PYTHON_BLADERF_LDFLAGS=') from None
        # Put library arguments after extension object files. Passing these
        # through LDFLAGS places them before the objects on setuptools' link
        # command; with --as-needed, libbladeRF is then dropped from DT_NEEDED.
        libbladerf_link_args = shlex_split(new_ldflags)

    elif PLATFORM.startswith('win'):
        include_path = 'C:\\Program Files\\BladeRF\\include'
        lib_path = 'C:\\Program Files\\BladeRF\\lib'
        libbladerf_h_paths = [include_path]

        if environ.get('PYTHON_BLADERF_INCLUDE_PATH', None) is None:
            new_cflags = f'-I"{include_path}"'
        else:
            include_path = environ.get('PYTHON_BLADERF_INCLUDE_PATH', '')
            new_cflags = f'-I"{include_path}"'
            libbladerf_h_paths = [include_path]

        if environ.get('PYTHON_BLADERF_LIB_PATH', None) is None:
            new_ldflags = f'-L"{lib_path}" -lbladeRF'
        else:
            lib_path = environ.get('PYTHON_BLADERF_LIB_PATH', '')
            new_ldflags = f'-L"{lib_path}" -lbladeRF'

        environ['CL'] = f'/I"{include_path}"'
        environ['LINK'] = f'/LIBPATH:"{lib_path}" bladeRF.lib'

    # Selected bladeRF headers must precede inherited compiler flags. GCC
    # searches -I directories in command-line order, and distutils puts
    # CFLAGS/CXXFLAGS before Extension.include_dirs. Appending the selected
    # path here allowed a stale system include path to win silently.
    selected_iquote_flags = ' '.join(
        f'-iquote {shlex_quote(directory)}'
        for directory in include_dirs_from_flags(new_cflags))
    environ['CFLAGS'] = (
        f'{selected_iquote_flags} {new_cflags} {cflags}').strip()
    if cxxflags is not None:
        environ['CXXFLAGS'] = (
            f'{selected_iquote_flags} {new_cflags} {cxxflags}').strip()
    environ['CPPFLAGS'] = (
        f'{selected_iquote_flags} {new_cflags} {cppflags}').strip()

    # LDFLAGS are part of the linker command, before extra_link_args. Put the
    # selected library directory first so an inherited -L path cannot bind
    # the wrapper to a different libbladeRF. Keep -lbladeRF in extra_link_args
    # after the extension objects to remain safe with --as-needed.
    selected_library_dirs = _library_search_flags(new_ldflags)
    environ['LDFLAGS'] = ' '.join(
        flag for flag in (selected_library_dirs, ldflags) if flag).strip()

else:
    libbladerf_h_paths = [environ.get('PYTHON_BLADERF_LIBBLADERF_H_PATH', '')]

if (PLATFORM != 'android' and
        getenv('PYTHON_BLADERF_RELEASE_BUILD') == '1'):
    runtime_path_flags = _runtime_path_flags(
        f'{ldflags} {new_ldflags}')
    if runtime_path_flags:
        raise RuntimeError(
            'PYTHON_BLADERF_RELEASE_BUILD=1 forbids runtime library search '
            'paths; remove these linker flags: '
            + ', '.join(runtime_path_flags)
        )

LIBBLADERF_HEADER_DEPENDS = [
    path.join(include_dir, header_name)
    for include_dir in libbladerf_h_paths
    for header_name in ('libbladeRF.h', 'bladeRF2.h')
    if path.isfile(path.join(include_dir, header_name))
]
# Each Cython module embeds the same whole-wrapper fingerprint. Make every
# input an explicit dependency of every extension so incremental builds cannot
# leave only the changed module carrying the new identity.
EXTENSION_DEPENDS = [
    *PXD_DEPENDS,
    *LIBBLADERF_HEADER_DEPENDS,
    *[
        source.relative_to(Path(__file__).resolve().parent).as_posix()
        for source in wrapper_source_inputs()
    ],
    path.join('build', 'wrapper_build_identity.pxi'),
]


class CustomBuildExt(build_ext):
    def run(self) -> None:  # type: ignore
        # A release build must never reuse developer objects from build/lib.
        # In particular, an extension previously linked with the sibling
        # checkout RUNPATH would otherwise be copied unchanged into a
        # nominally no-RPATH release wheel even when release linker flags are
        # supplied. Re-link every extension under the selected build mode.
        release_build = getenv('PYTHON_BLADERF_RELEASE_BUILD') == '1'
        force_cython = (release_build or
                        getenv('PYTHON_BLADERF_FORCE_CYTHON') == '1')
        if release_build:
            self.force = True

        source_identity = wrapper_source_identity(tuple(
            Path(header) for header in LIBBLADERF_HEADER_DEPENDS))
        write_wrapper_build_identity(source_identity)
        compile_env = {'ANDROID': PLATFORM == 'android'}
        self.distribution.ext_modules = cythonize(  # type: ignore
            self.distribution.ext_modules,
            compile_time_env=compile_env,
            force=force_cython,
        )
        # `build_ext.__init__` captured the original `.pyx` extensions
        # before the call above. Refresh its command-local copy as well;
        # otherwise Cython's build_ext cythonizes those stale entries a
        # second time without the compile-time environment (ANDROID).
        self.extensions = self.distribution.ext_modules
        # Setuptools 80 expects this attribute on Extension instances, but
        # Cython 3.2's `cythonize()` returns plain setuptools Extension
        # objects when sources have already been converted to C++.
        for ext in self.extensions:
            if not hasattr(ext, '_needs_stub'):
                ext._needs_stub = False
        super().run()  # type: ignore


class InstallWithPth(install):
    def run(self) -> None:  # type: ignore
        super().run()  # type: ignore

        if PLATFORM.startswith('win'):
            pth_code = (
                'import os; '
                'os.add_dll_directory(os.getenv("BLADERF_LIB_DIR", r"C:\\Program Files\\BladeRF\\lib"))'
            )
            with open(path.join(self.install_lib, "python_bladerf.pth"), mode='w', encoding='utf-8') as file:  # type: ignore
                file.write(pth_code)


setup(  # type: ignore
    name='python_bladerf',
    cmdclass={'build_ext': CustomBuildExt, 'install': InstallWithPth},
    install_requires=INSTALL_REQUIRES,
    setup_requires=SETUP_REQUIRES,
    ext_modules=[
        Extension(  # type: ignore
            name='python_bladerf.pylibbladerf.pybladerf',
            sources=['python_bladerf/pylibbladerf/pybladerf.pyx'],
            include_dirs=['python_bladerf/pylibbladerf', *libbladerf_h_paths, numpy.get_include()],
            extra_compile_args=['-w'],
            extra_link_args=libbladerf_link_args,
            depends=EXTENSION_DEPENDS,
            language='c++',
        ),
        Extension(  # type: ignore
            name='python_bladerf.pybladerf_tools.pybladerf_sweep',
            sources=['python_bladerf/pybladerf_tools/pybladerf_sweep.pyx'],
            include_dirs=['python_bladerf/pylibbladerf', 'python_bladerf/pybladerf_tools', *libbladerf_h_paths, numpy.get_include()],
            extra_compile_args=['-w'],
            extra_link_args=libbladerf_link_args,
            depends=EXTENSION_DEPENDS,
            language='c++',
        ),
        Extension(  # type: ignore
            name='python_bladerf.pybladerf_tools.pybladerf_scan',
            sources=['python_bladerf/pybladerf_tools/pybladerf_scan.pyx'],
            include_dirs=['python_bladerf/pylibbladerf', 'python_bladerf/pybladerf_tools', *libbladerf_h_paths, numpy.get_include()],
            extra_compile_args=['-w'],
            extra_link_args=libbladerf_link_args,
            depends=EXTENSION_DEPENDS,
            language='c++',
        ),
        Extension(  # type: ignore
            name='python_bladerf.pybladerf_tools.pybladerf_transfer',
            sources=['python_bladerf/pybladerf_tools/pybladerf_transfer.pyx'],
            include_dirs=['python_bladerf/pylibbladerf', 'python_bladerf/pybladerf_tools', *libbladerf_h_paths, numpy.get_include()],
            extra_compile_args=['-w'],
            extra_link_args=libbladerf_link_args,
            depends=EXTENSION_DEPENDS,
            language='c++',
        ),
    ],
    include_package_data=True,
    packages=find_packages(),
    package_dir={'': '.'},
    zip_safe=False,
)
