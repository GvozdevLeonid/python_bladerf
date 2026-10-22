"""RX spatial FIR binding: input validation and symbol presence, no hardware."""
import numpy as np
import pytest

from python_bladerf.pylibbladerf import pybladerf

METHODS = (
    "pybladerf_set_rx_spatial_fir",
    "pybladerf_get_rx_spatial_fir",
    "pybladerf_reset_rx_spatial_fir",
    "pybladerf_get_rx_spatial_fir_status",
)


def _dev():
    # Without __init__: no device is opened; validation runs before any C call.
    return pybladerf.PyBladerfDevice.__new__(pybladerf.PyBladerfDevice)


@pytest.mark.parametrize("name", METHODS)
def test_methods_present_in_built_extension(name):
    assert callable(getattr(pybladerf.PyBladerfDevice, name))


@pytest.mark.parametrize("bad", [
    np.zeros((2, 2, 5, 2), dtype=np.int32),
    np.zeros((2, 2, 5, 2), dtype=np.float32),
    np.zeros((2, 2, 5), dtype=np.int16),
    np.zeros((2, 2, 5, 3), dtype=np.int16),
    np.zeros((2, 2, 4, 2), dtype=np.int16),
    [[[[0, 0]] * 5] * 2] * 2,
    None,
])
def test_set_rejects_bad_coef(bad):
    with pytest.raises(ValueError):
        _dev().pybladerf_set_rx_spatial_fir(bad)


@pytest.mark.parametrize("sym", [
    b"bladerf_set_rx_spatial_fir",
    b"bladerf_get_rx_spatial_fir",
    b"bladerf_reset_rx_spatial_fir",
    b"bladerf_get_rx_spatial_fir_status",
])
def test_extension_links_c_symbols(sym):
    with open(pybladerf.__file__, "rb") as f:
        assert sym + b"\x00" in f.read()
