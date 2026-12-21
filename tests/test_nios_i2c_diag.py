import pytest

from python_bladerf.pylibbladerf.pybladerf import (
    PYBLADERF_ERR_INVAL,
    PyBladerfDevice,
)


def test_unopened_device_reaches_native_null_check():
    with pytest.raises(PYBLADERF_ERR_INVAL):
        PyBladerfDevice().pybladerf_get_nios_i2c_diag()


def test_fpga_image_path_unopened_device_reaches_native_null_check():
    with pytest.raises(PYBLADERF_ERR_INVAL):
        PyBladerfDevice().pybladerf_get_fpga_image_path()
