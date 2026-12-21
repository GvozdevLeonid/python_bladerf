import pytest

from python_bladerf.pylibbladerf.pybladerf import (
    PYBLADERF_ERR_INVAL,
    PYBLADERF_QUICK_TUNE_NIOS_SLOTS,
    PYBLADERF_QUICK_TUNE_PROFILE_LEN,
    PyBladerfDevice,
    pybladerf_quick_tune,
)


def test_profile_constants_match_libbladerf_header():
    assert PYBLADERF_QUICK_TUNE_PROFILE_LEN == 20
    assert PYBLADERF_QUICK_TUNE_NIOS_SLOTS == 16


def test_load_profile_rejects_malformed_arguments_before_native():
    device = PyBladerfDevice()
    image = bytes(PYBLADERF_QUICK_TUNE_PROFILE_LEN)
    for bad_image in (image[:-1], image + b'\0', b''):
        with pytest.raises(ValueError):
            device.pybladerf_load_quick_tune_profile(0, bad_image, 0)
    with pytest.raises(TypeError):
        device.pybladerf_load_quick_tune_profile(0, list(image), 0)
    for slot in (-1, PYBLADERF_QUICK_TUNE_NIOS_SLOTS, 1.0, True, '0'):
        with pytest.raises(ValueError):
            device.pybladerf_load_quick_tune_profile(0, image, slot)
    for channel in (-1, 4, True):
        with pytest.raises(ValueError):
            device.pybladerf_load_quick_tune_profile(channel, image, 0)


def test_get_profile_rejects_non_quick_tune_before_native():
    device = PyBladerfDevice()
    with pytest.raises(TypeError):
        device.pybladerf_get_quick_tune_profile(0, None)
    with pytest.raises(ValueError):
        device.pybladerf_get_quick_tune_profile(4, pybladerf_quick_tune())


def test_unopened_device_reaches_native_null_check():
    device = PyBladerfDevice()
    with pytest.raises(PYBLADERF_ERR_INVAL):
        device.pybladerf_get_quick_tune_profile(0, pybladerf_quick_tune())
    with pytest.raises(PYBLADERF_ERR_INVAL):
        device.pybladerf_load_quick_tune_profile(
            0, bytes(PYBLADERF_QUICK_TUNE_PROFILE_LEN), 3)
