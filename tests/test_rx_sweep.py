import pytest

from python_bladerf.pylibbladerf.pybladerf import (
    PYBLADERF_ERR_INVAL,
    PYBLADERF_RX_SWEEP_END,
    PYBLADERF_RX_SWEEP_F_CERTIFIED,
    PYBLADERF_RX_SWEEP_F_EXECUTED_VALID,
    PYBLADERF_RX_SWEEP_F_PLL_LOCKED,
    PYBLADERF_RX_SWEEP_F_READBACK_VALID,
    PYBLADERF_RX_SWEEP_FAILED,
    PYBLADERF_RX_SWEEP_QUEUE_DEPTH,
    PYBLADERF_RX_SWEEP_SUCCESS,
    PyBladerfDevice,
    pybladerf_quick_tune,
    pybladerf_rx_sweep_label,
)

CERTIFIED = (PYBLADERF_RX_SWEEP_F_EXECUTED_VALID | PYBLADERF_RX_SWEEP_F_PLL_LOCKED |
             PYBLADERF_RX_SWEEP_F_CERTIFIED)


def _record(sequence, status, scheduled, flags=0, certified_start=0, frequency=0):
    return {
        'sequence': sequence, 'status': status, 'flags': flags,
        'failure_stage': 0, 'nios_profile': 0, 'frequency': frequency,
        'readback_frequency': 0, 'scheduled_timestamp': scheduled,
        'executed_timestamp': certified_start, 'certified_start': certified_start,
    }


def test_queue_depth_matches_nios():
    assert PYBLADERF_RX_SWEEP_QUEUE_DEPTH == 16


def test_label_applies_libbladerf_rule():
    records = [
        _record(1, PYBLADERF_RX_SWEEP_SUCCESS, 1000, CERTIFIED, 1100, 100),
        _record(2, PYBLADERF_RX_SWEEP_FAILED, 2000),
        _record(3, PYBLADERF_RX_SWEEP_SUCCESS, 3000, CERTIFIED, 3100, 300),
        _record(4, PYBLADERF_RX_SWEEP_END, 4000),
    ]
    assert pybladerf_rx_sweep_label(records, 999) is None
    assert pybladerf_rx_sweep_label(records, 1099) is None
    assert pybladerf_rx_sweep_label(records, 1100) == 0
    assert pybladerf_rx_sweep_label(records, 1999) == 0
    assert pybladerf_rx_sweep_label(records, 2500) is None
    assert pybladerf_rx_sweep_label(records, 3999) == 2
    assert pybladerf_rx_sweep_label(records, 4000) is None
    # A gap in sequence certifies nothing across it.
    assert pybladerf_rx_sweep_label([records[0], records[2], records[3]], 1500) is None
    assert pybladerf_rx_sweep_label([], 1500) is None


def test_label_rejects_malformed_records():
    good = _record(1, PYBLADERF_RX_SWEEP_SUCCESS, 1000, CERTIFIED, 1100)
    with pytest.raises(ValueError):
        pybladerf_rx_sweep_label([good], -1)
    with pytest.raises(ValueError):
        pybladerf_rx_sweep_label([dict(good, status=256)], 1500)
    with pytest.raises(KeyError):
        pybladerf_rx_sweep_label([{'sequence': 1}], 1500)


def test_session_calls_validate_before_native():
    device = PyBladerfDevice()
    with pytest.raises(ValueError):
        device.pybladerf_rx_sweep_begin(0, -1)
    with pytest.raises(TypeError):
        device.pybladerf_rx_sweep_schedule(0, 1000, 100, None)
    with pytest.raises(ValueError):
        device.pybladerf_rx_sweep_schedule(0, 0, 100, pybladerf_quick_tune())
    with pytest.raises(ValueError):
        device.pybladerf_rx_sweep_completions(0, 0)
    with pytest.raises(ValueError):
        device.pybladerf_rx_sweep_end(4)


def test_unopened_device_reaches_native_null_check():
    device = PyBladerfDevice()
    with pytest.raises(PYBLADERF_ERR_INVAL):
        device.pybladerf_rx_sweep_begin(0, 10)
    with pytest.raises(PYBLADERF_ERR_INVAL):
        device.pybladerf_rx_sweep_completions(0)
    with pytest.raises(PYBLADERF_ERR_INVAL):
        device.pybladerf_rx_sweep_end(0)


def test_sweep_events_are_named_and_rx_only():
    from python_bladerf.pylibbladerf import pybladerf as P
    begin = P.PYBLADERF_RF_EVT_RX_SWEEP_BEGIN
    end = P.PYBLADERF_RF_EVT_RX_SWEEP_END
    assert P._rf_event_name(begin) == 'rx_sweep_begin'
    assert P._rf_event_name(end) == 'rx_sweep_end'
    begin_fields = P._rf_event_validity_fields(begin, 0)
    end_fields = P._rf_event_validity_fields(end, 0)
    # The epoch stays open; only the LO certificate moves to sweep records.
    assert "iq_valid" not in begin_fields
    assert begin_fields["rx_lo_certified_by"] == "sweep_records"
    assert begin_fields['rx_sweep_active'] is True
    assert 'event_type_unknown' not in begin_fields
    assert 'tx_valid' not in begin_fields and 'tx_valid' not in end_fields
    assert end_fields['rx_sweep_active'] is False


def test_gain_table_region_boundaries():
    from python_bladerf.pylibbladerf import pybladerf as P
    assert P.PYBLADERF_RX_GAIN_TABLE_REGION_0_END_HZ == 1_300_000_000
    assert P.PYBLADERF_RX_GAIN_TABLE_REGION_1_END_HZ == 4_000_000_000
    assert P.pybladerf_rx_gain_table_region(925_000_000) == 0
    assert P.pybladerf_rx_gain_table_region(1_300_000_000) == 0
    assert P.pybladerf_rx_gain_table_region(1_300_000_001) == 1
    assert P.pybladerf_rx_gain_table_region(4_000_000_000) == 1
    assert P.pybladerf_rx_gain_table_region(5_800_000_000) == 2
    with pytest.raises(ValueError):
        P.pybladerf_rx_gain_table_region(-1)


def test_sweep_begin_keeps_sync_rx_delivery_open():
    """Live 0.32 defect: every sync_rx inside a session raised 'RX delivery
    revoked by RF events' because the SWEEP_BEGIN event closed the Python
    delivery fence. Replay the batch the dispatcher sees: an open epoch's
    first-valid-host-data event, then SWEEP_BEGIN, then SWEEP_END."""
    from python_bladerf.pylibbladerf import pybladerf as P

    def event(event_type):
        fields = P._rf_event_validity_fields(event_type, 0)
        return {'event_name': P._rf_event_name(event_type), **fields}

    begin = event(P.PYBLADERF_RF_EVT_RX_SWEEP_BEGIN)
    end = event(P.PYBLADERF_RF_EVT_RX_SWEEP_END)
    open_epoch = {'event_name': 'rx_first_valid_host_data', 'iq_valid': True}

    revoked = P._rx_delivery_revoked_after_events(False, [open_epoch])
    assert revoked is False
    assert P._rx_delivery_revoked_after_events(revoked, [begin]) is False
    assert P._rx_revocation_reason(begin) is None
    # Ending the session revokes, and the reason names the event.
    assert P._rx_delivery_revoked_after_events(False, [begin, end]) is True
    assert P._last_rx_revocation_reason([begin, end]) == \
        'rx_sweep_end:iq_valid=False'


def test_readback_valid_flag_matches_libbladerf():
    assert PYBLADERF_RX_SWEEP_F_READBACK_VALID == 1 << 4
