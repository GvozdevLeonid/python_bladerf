"""Every libbladeRF call that can touch the device must run under `with nogil:`.

A call that keeps the GIL blocks the RX ring drain and watchdog threads for
the whole USB/NIOS/SPI transaction. The check is static: each
`cbladerf.bladerf_*(` call in pybladerf.pyx must have a `with nogil:` block
among its enclosing blocks, unless the function is listed in NO_DEVICE_ACCESS.
"""
import re
from pathlib import Path

PYX = Path(__file__).resolve().parents[1] / 'python_bladerf' / 'pylibbladerf' / 'pybladerf.pyx'

# Functions that never reach the device: error strings, string/struct parsing
# and matching, logging/library config, host-side buffer reordering, freeing
# host memory, and static board-table lookups.
NO_DEVICE_ACCESS = {
    'bladerf_strerror',
    'bladerf_backend_str',
    'bladerf_free_device_list',
    'bladerf_free_gain_calibration_copy',
    'bladerf_get_devinfo_from_str',
    'bladerf_devinfo_matches',
    'bladerf_devstr_matches',
    'bladerf_set_usb_reset_on_open',
    'bladerf_log_set_verbosity',
    'bladerf_library_version',
    'bladerf_interleave_stream_buffer',
    'bladerf_deinterleave_stream_buffer',
    'bladerf_get_board_name',
    'bladerf_get_channel_count',
    'bladerf_is_loopback_mode_supported',
}

CALL = re.compile(r'cbladerf\.(bladerf_\w+)\(')


def _indent(line: str) -> int:
    return len(line) - len(line.lstrip())


def _under_nogil(lines: list[str], i: int) -> bool:
    ind = _indent(lines[i])
    for j in range(i - 1, -1, -1):
        if not lines[j].strip():
            continue
        if _indent(lines[j]) < ind:
            if lines[j].strip().startswith('with nogil'):
                return True
            ind = _indent(lines[j])
    return False


def _device_calls():
    lines = PYX.read_text().split('\n')
    for i, line in enumerate(lines):
        s = line.strip()
        if s.startswith(('#', 'cdef ', 'ctypedef ')):
            continue
        # skip calls inside f-strings / expressions that only format text
        for m in CALL.finditer(line):
            yield i + 1, m.group(1), _under_nogil(lines, i)


def test_device_calls_release_gil():
    offenders = [
        f'{PYX.name}:{n} {name}'
        for n, name, ok in _device_calls()
        if not ok and name not in NO_DEVICE_ACCESS
    ]
    assert not offenders, 'device calls holding the GIL:\n' + '\n'.join(offenders)


def test_exception_list_has_no_stale_entries():
    seen = {name for _, name, _ in _device_calls()}
    assert NO_DEVICE_ACCESS <= seen, sorted(NO_DEVICE_ACCESS - seen)


def test_wrapped_call_count_is_substantial():
    wrapped = sum(1 for _, _, ok in _device_calls() if ok)
    assert wrapped >= 140
