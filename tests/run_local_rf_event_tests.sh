#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
bladerf_root="${BLADERF_SOURCE_DIR:-$(cd "$repo_root/../bladerf" && pwd)}"
python_bin="${PYTHON:-$repo_root/.venv/bin/python}"
include_dir="$bladerf_root/host/libraries/libbladeRF/include"
build_dir="${BLADERF_HOST_BUILD_DIR:-$bladerf_root/host/build}"
library_dir="$build_dir/output"
library_file="$library_dir/libbladeRF.so"
build_jobs="${BLADERF_BUILD_JOBS:-2}"

if [[ ! -x "$python_bin" ]]; then
    python_bin="${PYTHON_FALLBACK:-python3}"
fi
if [[ ! -f "$include_dir/libbladeRF.h" ]]; then
    echo "sibling bladeRF headers are required" >&2
    echo "expected: $include_dir/libbladeRF.h" >&2
    exit 2
fi
if [[ ! "$build_jobs" =~ ^[1-9][0-9]*$ ]]; then
    echo "BLADERF_BUILD_JOBS must be a positive integer" >&2
    exit 2
fi

# Version.cmake fingerprints staged/modified tracked files. Git's default
# dirty check does not include untracked files, so a newly added C/NIOS/FPGA
# source could affect an incremental build without changing the version used
# below to identify libbladeRF. The release test must not accept that ambiguous
# source snapshot. Ignore generated build/output directories by asking git
# only about source roots, and apply the same guard to the nested active no-OS
# checkout.
is_build_source_path() {
    case "$1" in
        *.c|*.cc|*.cpp|*.cxx|*.h|*.hh|*.hpp|*.hxx|*.s|*.S|*.v|*.sv|*.vhd|*.vhdl|\
        *.qip|*.qsf|*.qsys|*.tcl|*.cmake|*.mk|*.py|*.sh|*.xml|CMakeLists.txt|Makefile|*/Makefile)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

untracked_source_paths="$(git -C "$bladerf_root" ls-files --others --exclude-standard -- \
    host/cmake host/libraries/libbladeRF host/common fpga_common \
    firmware firmware_common hdl/fpga/ip hdl/fpga/platforms \
    thirdparty/analogdevicesinc/no-OS_local | while IFS= read -r source_path; do
        if is_build_source_path "$source_path"; then
            printf '%s\n' "$source_path"
        fi
    done)"
nios_no_os_root="$bladerf_root/thirdparty/analogdevicesinc/no-OS"
if [[ -d "$nios_no_os_root/.git" || -f "$nios_no_os_root/.git" ]]; then
    no_os_untracked_paths="$(git -C "$nios_no_os_root" ls-files --others --exclude-standard | while IFS= read -r source_path; do
        if is_build_source_path "$source_path"; then
            printf 'thirdparty/analogdevicesinc/no-OS/%s\n' "$source_path"
        fi
    done)"
    untracked_source_paths+="${untracked_source_paths:+$'\n'}$no_os_untracked_paths"
fi
if [[ -n "$untracked_source_paths" ]]; then
    echo "untracked build sources make the libbladeRF revision ambiguous:" >&2
    printf '  %s\n' "$untracked_source_paths" >&2
    echo "commit or remove these source files before running release qualification" >&2
    exit 6
fi

# CMake captures the git revision in version.h at configure time. A plain
# `cmake --build` after a commit can leave an otherwise up-to-date shared
# library advertising the previous commit. Reconfigure first so this release
# check always pairs the current host source and Python wrapper.
cmake -S "$bladerf_root/host" -B "$build_dir"
cmake --build "$build_dir" --target libbladerf_shared --parallel "$build_jobs"
if [[ ! -f "$library_file" ]]; then
    echo "libbladeRF build did not produce $library_file" >&2
    exit 2
fi

export PYTHONPATH="$repo_root${PYTHONPATH:+:$PYTHONPATH}"
export PYTHON_BLADERF_CFLAGS="-I$include_dir"
export PYTHON_BLADERF_LDFLAGS="-L$library_dir -lbladeRF -Wl,-rpath,$library_dir"
export PYTHON_BLADERF_FORCE_CYTHON=1
export LD_LIBRARY_PATH="$library_dir${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
unset PYTHON_BLADERF_RELEASE_BUILD
unset LD_PRELOAD

cd "$repo_root"
"$python_bin" setup.py build_ext --inplace --force

extension_path="$($python_bin -c 'import pathlib; import python_bladerf.pylibbladerf.pybladerf as m; print(pathlib.Path(m.__file__).resolve())')"
case "$extension_path" in
    "$repo_root"/*) ;;
    *)
        echo "Python imported an extension outside this checkout: $extension_path" >&2
        exit 3
        ;;
esac

"$python_bin" -c 'import importlib; from python_bladerf._build_identity import wrapper_source_identity; expected = wrapper_source_identity(); names = ("python_bladerf.pylibbladerf.pybladerf", "python_bladerf.pybladerf_tools.pybladerf_sweep", "python_bladerf.pybladerf_tools.pybladerf_scan", "python_bladerf.pybladerf_tools.pybladerf_transfer"); modules = [importlib.import_module(name) for name in names]; identities = {module.pybladerf_wrapper_source_identity() for module in modules}; assert identities == {expected}, f"stale Cython extension: embedded {identities}, current source {expected}"'

for api in pybladerf_add_rf_event_callback pybladerf_rf_events_since pybladerf_rx_transition_get_events pybladerf_sync_tx pybladerf_set_rx_spatial_fir pybladerf_reset_rx_spatial_fir pybladerf_get_rx_spatial_fir_status; do
    "$python_bin" -c "from python_bladerf.pylibbladerf.pybladerf import PyBladerfDevice; assert hasattr(PyBladerfDevice, '$api'), '$api missing from imported extension'"
done

resolved_library="$(ldd "$extension_path" | awk '$1 == "libbladeRF.so.2" { print $3; exit }')"
expected_library="$(readlink -f "$library_dir/libbladeRF.so.2")"
if [[ -z "$resolved_library" || "$(readlink -f "$resolved_library")" != "$expected_library" ]]; then
    echo "extension resolved the wrong libbladeRF: ${resolved_library:-unresolved}" >&2
    echo "expected: $expected_library" >&2
    exit 4
fi

bladerf_commit="$(git -C "$bladerf_root" rev-parse --short HEAD)"
version_cmake="$bladerf_root/host/libraries/libbladeRF/CMakeLists.txt"
version_major="$(sed -n \
    's/^set(VERSION_INFO_MAJOR[[:space:]]*\([0-9][0-9]*\).*/\1/p' \
    "$version_cmake" | head -n 1)"
version_minor="$(sed -n \
    's/^set(VERSION_INFO_MINOR[[:space:]]*\([0-9][0-9]*\).*/\1/p' \
    "$version_cmake" | head -n 1)"
version_patch="$(sed -n \
    's/^set(VERSION_INFO_PATCH[[:space:]]*\([0-9][0-9]*\).*/\1/p' \
    "$version_cmake" | head -n 1)"
if [[ -z "$version_major" || -z "$version_minor" || -z "$version_patch" ]]; then
    echo "unable to read libbladeRF version from $version_cmake" >&2
    exit 5
fi
dirty_suffix=""
if ! git -C "$bladerf_root" diff-index --quiet HEAD --; then
    dirty_hash="$(git -C "$bladerf_root" diff --binary --submodule=diff HEAD -- | sha256sum | cut -c1-12)"
    if [[ -z "$dirty_hash" ]]; then
        echo "unable to fingerprint dirty bladeRF source tree" >&2
        exit 5
    fi
    dirty_suffix="-dirty-$dirty_hash"
fi
expected_version="$version_major.$version_minor.$version_patch"
expected_version+="-git-$bladerf_commit$dirty_suffix"
runtime_version="$($python_bin -c 'from python_bladerf.pylibbladerf.pybladerf import pybladerf_library_version; print(pybladerf_library_version().describe)')"
if [[ "$runtime_version" != "$expected_version" ]]; then
    echo "loaded libbladeRF build does not match the sibling source revision" >&2
    echo "loaded:   $runtime_version" >&2
    echo "expected: $expected_version" >&2
    echo "host library version remains stale after the automatic rebuild" >&2
    exit 5
fi

echo "Python extension: $extension_path"
echo "libbladeRF: $expected_library"
echo "libbladeRF build: $runtime_version"
"$python_bin" -m pytest -q \
    tests/test_rf_event_notifications.py \
    tests/test_sweep_helpers.py
