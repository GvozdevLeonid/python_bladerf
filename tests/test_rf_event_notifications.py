from python_bladerf.pylibbladerf.pybladerf import (
    _clear_sync_rx_output,
    _make_rx_callback_metadata,
    _make_rf_event_poller_failure,
    _RFEventCallbackErrors,
    RF_INVALIDATE_BANDWIDTH,
    RF_INVALIDATE_BOOTLOADER,
    RF_INVALIDATE_FPGA_RX_FAULT,
    RF_FPGA_RX_FAULT_CAUSES_VALID,
    RF_FPGA_RX_FAULT_GPIF_TIMEOUT,
    RF_FPGA_RX_FAULT_FIFO_ABORT,
    RF_INVALIDATE_FPGA_STATUS_UNAVAILABLE,
    RF_INVALIDATE_RFIC_PLL_UNLOCKED,
    RF_INVALIDATE_RFIC_ENSM_NOT_RX,
    RF_INVALIDATE_RFIC_STATUS_UNAVAILABLE,
    RF_INVALIDATE_RFIC_BBPLL_UNLOCKED,
    RF_INVALIDATE_FPGA_RX_LOSS_STATUS_UNAVAILABLE,
    RF_INVALIDATE_RX_CHANNEL_STATE_CHANGED,
    RF_INVALIDATE_RX_CHANNEL_STATUS_UNAVAILABLE,
    RF_REQUIRE_PLL_LOCKED,
    RF_REQUIRE_ENSM_RX,
    RF_REQUIRE_DATAPATH_ARMED,
    RF_REQUIRE_EPOCH_VALID,
    RF_REQUIRE_BBPLL_LOCKED,
    RF_REQUIRE_FIRST_HOST_DATA,
    RF_REQUIRE_RX_X2_HOST_DATA,
    RF_REQUIRE_RX_RFDC_CAL_DONE,
    RF_STREAM_STATUS_FPGA_RX_LOSS,
    RF_STREAM_STATUS_SYNC_RX_QUEUE,
    RF_STREAM_STATUS_ASYNC_USB,
    RF_STREAM_STATUS_TIMESTAMP_DISCONTINUITY,
    RF_STREAM_STATUS_RUNTIME_STATE_FAULT,
    RF_STREAM_STATUS_SYNC_RX_RING_FULL,
    RF_STREAM_STATUS_SYNC_RX_REORDER,
    RF_STREAM_STATUS_SYNC_RX_SEQUENCE_TRACKER,
    RF_EVENT_F_RX_CLIPPING_RX1,
    RF_EVENT_F_RX_CLIPPING_RX2,
    RF_INVALIDATE_CLOCK,
    RF_INVALIDATE_CORRECTION,
    RF_INVALIDATE_DEVICE_RESET,
    RF_INVALIDATE_FPGA_RELOAD,
    RF_INVALIDATE_FREQUENCY,
    RF_INVALIDATE_GAIN,
    RF_INVALIDATE_GAIN_MODE,
    RF_INVALIDATE_LOOPBACK,
    RF_INVALIDATE_MODULE,
    RF_INVALIDATE_RF_PORT,
    RF_INVALIDATE_RFIC_REG,
    RF_INVALIDATE_RX_FIR,
    RF_INVALIDATE_TX_FIR,
    RF_INVALIDATE_CONFIG_GPIO,
    RF_INVALIDATE_WISHBONE,
    RF_INVALIDATE_TRIGGER,
    RF_INVALIDATE_FEATURE,
    RF_INVALIDATE_RX_MUX,
    RF_INVALIDATE_SAMPLE_RATE,
    RF_INVALIDATE_STREAM_CONFIG,
    RF_INVALIDATE_TUNING_MODE,
    RF_EVENT_F_FPGA_TIMESTAMP_VALID,
    RF_EVENT_F_RX_X2_LAYOUT,
    RF_EVENT_F_TRANSITION_RX2,
    RF_EVENT_F_TRANSITION_CHANNEL_VALID,
    RF_EVENT_F_SOURCE_PROVENANCE_UNKNOWN,
    RF_EVENT_F_NIOS_FAILURE_STAGE_VALID,
    RF_NIOS_FAILURE_PLL_LOCK_TIMEOUT,
    RF_NIOS_FAILURE_TX_QUAD_CALIBRATION,
    RF_NIOS_FAILURE_RFIC_FAULTED,
    RF_NIOS_FAILURE_SCHEDULE,
    RF_NIOS_FAILURE_TIMER_STOPPED,
    RF_NIOS_FAILURE_INTERNAL,
    RF_EVT_NIOS_RETUNE_RESPONSE,
    RF_EVT_RX_RETUNE_FAILED,
    RF_EVT_TX_RETUNE_FAILED,
    PYBLADERF_META_STATUS_OVERRUN,
    RF_WITHHELD_DEVICE_LOST,
    RF_WITHHELD_SHORT_TRANSFER,
    RF_WITHHELD_SYNC_TIMEOUT,
    RF_WITHHELD_RX_CHANNEL_SELECTION,
    RF_WITHHELD_TIMESTAMP_DISCONTINUITY,
    RF_WITHHELD_USB_OVERFLOW,
    RF_WITHHELD_USB_TIMEOUT,
    RF_WITHHELD_USB_TRANSFER_ERROR,
    PyBladerfDevice,
    pybladerf_channel_layout,
    pybladerf_correction,
    pybladerf_format,
    pybladerf_trigger_signal,
    pybladerf_metadata,
    pybladerf_quick_tune,
    pybladerf_rf_switch_config,
    pybladerf_stream,
    pybladerf_trigger,
    _rf_event_poll_loop,
    _reject_rf_event_poller_close,
    _reject_rf_event_callback_close,
    _reject_rf_event_callback_deinit,
    _start_rf_event_poller,
    _remove_last_rf_event_callback,
    _begin_rx_data_delivery,
    _dispatch_rf_event_batch,
    pybladerf_log_set_verbosity,
    _mark_rf_event_validity_untrusted,
    _correlate_rx_invalidation_channel,
    _dispatch_rx_data_withheld,
    _rx_delivery_revoked_after_events,
    _annotate_stale_rx_events,
    _rf_event_name,
    _rf_event_nios_failure_stage,
    _rf_event_dispatch_request,
    _rf_event_completion_failed,
    _require_no_async_streams,
    _rf_event_frequency_fields,
    _rf_event_notifications,
    _rf_event_registration_cursor,
    _rf_event_validity_fields,
    _rf_invalidation_reason,
    _dispatch_rf_events_then_raise,
    PYBLADERF_ERR_WOULD_BLOCK,
    PYBLADERF_ERR_ABORTED,
    raise_error,
    pybladerf_version,
)
import gc
import threading
import weakref

import numpy as np
import pytest

RX_INVALID_FIELDS = {
    "iq_valid": False,
    "rx_epoch_valid": False,
    "affected_rx_channels": ["RX1", "RX2"],
}


def test_nios_failure_stage_is_decoded_only_on_stage_tagged_events():
    assert _rf_event_nios_failure_stage(
        RF_EVT_NIOS_RETUNE_RESPONSE,
        RF_EVENT_F_NIOS_FAILURE_STAGE_VALID,
        RF_NIOS_FAILURE_PLL_LOCK_TIMEOUT) == 'pll_lock_timeout'
    assert _rf_event_nios_failure_stage(
        RF_EVT_NIOS_RETUNE_RESPONSE, 0,
        RF_NIOS_FAILURE_PLL_LOCK_TIMEOUT) is None


def test_deferred_rx_retune_failure_stage_reaches_python_event():
    flags = RF_EVENT_F_NIOS_FAILURE_STAGE_VALID
    assert _rf_event_nios_failure_stage(
        RF_EVT_RX_RETUNE_FAILED, flags,
        RF_NIOS_FAILURE_TX_QUAD_CALIBRATION) == 'tx_quad_calibration'
    assert _rf_event_nios_failure_stage(
        RF_EVT_RX_RETUNE_FAILED, flags,
        RF_NIOS_FAILURE_RFIC_FAULTED) == 'rfic_faulted'
    assert _rf_event_nios_failure_stage(
        RF_EVT_RX_RETUNE_FAILED, flags,
        RF_NIOS_FAILURE_SCHEDULE) == 'schedule'
    assert _rf_event_nios_failure_stage(
        RF_EVT_RX_RETUNE_FAILED, flags,
        RF_NIOS_FAILURE_TIMER_STOPPED) == 'timer_stopped'
    assert _rf_event_nios_failure_stage(
        RF_EVT_RX_RETUNE_FAILED, flags,
        RF_NIOS_FAILURE_INTERNAL) == 'internal'


def test_deferred_tx_retune_failure_stage_reaches_python_event():
    assert _rf_event_nios_failure_stage(
        RF_EVT_TX_RETUNE_FAILED,
        RF_EVENT_F_NIOS_FAILURE_STAGE_VALID,
        RF_NIOS_FAILURE_PLL_LOCK_TIMEOUT) == 'pll_lock_timeout'
    assert _rf_event_frequency_fields(
        RF_EVT_TX_RETUNE_FAILED, 915_000_000, 0) == {
            'requested_tx_lo_hz': 915_000_000,
            'readback_tx_lo_hz': None,
        }
    tx_fields = _rf_event_validity_fields(
        RF_EVT_TX_RETUNE_FAILED,
        RF_EVENT_F_NIOS_FAILURE_STAGE_VALID,
        RF_NIOS_FAILURE_PLL_LOCK_TIMEOUT,
        7,
    )
    assert tx_fields['tx_valid'] is False
    assert 'tx_retune_failure_count' not in tx_fields


def test_version_description_keeps_owned_python_bytes_alive():
    version = pybladerf_version()
    version.describe = "wrapper-owned description"
    gc.collect()
    assert version.describe == "wrapper-owned description"

    version.describe = None
    assert version.describe == ""


def test_transition_close_status_maps_to_explicit_python_exception():
    with pytest.raises(PYBLADERF_ERR_ABORTED) as exc_info:
        raise_error("bladerf_rx_transition_wait()", -21)
    assert exc_info.value.code == -21


def test_transition_wait_distinguishes_pending_dispatch_from_callback_failure():
    assert not _rf_event_completion_failed(7, 7)
    assert _rf_event_completion_failed(7, 8)


def test_device_close_is_rejected_from_stream_callback_context():
    device = PyBladerfDevice()
    with pytest.raises(RuntimeError, match='stream callback'):
        device.pybladerf_invoke_stream_callback(device.pybladerf_close)


def test_stream_deinit_is_rejected_from_stream_callback_context():
    device = PyBladerfDevice()
    stream = pybladerf_stream()
    with pytest.raises(RuntimeError, match='stream callback'):
        device.pybladerf_invoke_stream_callback(
            lambda: device.pybladerf_deinit_stream(stream))


def test_stream_deinit_is_rejected_from_rf_event_callback_context():
    current_thread_id = threading.get_ident()
    with pytest.raises(RuntimeError, match='RF event callback'):
        _reject_rf_event_callback_deinit(current_thread_id,
                                         current_thread_id)


def test_register_and_correction_inputs_reject_narrowing_before_native_call():
    device = PyBladerfDevice()
    with pytest.raises(ValueError):
        device.pybladerf_schedule_retune(0x100000000, 0, 1)
    with pytest.raises(ValueError):
        device.pybladerf_get_rfic_register(0x400)
    with pytest.raises(ValueError):
        device.pybladerf_set_rfic_register(0x400, 0)
    with pytest.raises(ValueError):
        device.pybladerf_set_rfic_register(0, 0x100)
    with pytest.raises(ValueError):
        device.pybladerf_get_pll_register(4)
    with pytest.raises(ValueError):
        device.pybladerf_get_rfic_register(True)
    with pytest.raises(ValueError):
        device.pybladerf_set_correction(
            0, pybladerf_correction.PYBLADERF_CORR_PHASE, True)
    with pytest.raises(ValueError):
        device.pybladerf_set_pll_register(4, 0)
    with pytest.raises(ValueError):
        device.pybladerf_set_correction(
            0, pybladerf_correction.PYBLADERF_CORR_PHASE, 4097)


def test_rx_transition_apis_validate_rx_channels_and_transaction_ids():
    device = PyBladerfDevice()
    assert device._PyBladerfDevice__validate_uint32(0, 'timeout_ms') == 0
    for channel in (-1, 1, 3, 4, 255, 0x100000000):
        with pytest.raises(ValueError):
            device.pybladerf_rx_transition_begin(channel, 1_835_000_000, 0, 1000)
        with pytest.raises(ValueError):
            device.pybladerf_rx_capture_close(channel)

    for transaction_id in (0, -1, 0x100000000, 1.5, '1'):
        with pytest.raises(ValueError):
            device.pybladerf_rx_transition_get_events(transaction_id)
        with pytest.raises(ValueError):
            device.pybladerf_rx_transition_get_nios_timing(transaction_id)

    with pytest.raises(ValueError):
        device.pybladerf_rx_transition_begin(
            0, True, 0, 1000)
    with pytest.raises(ValueError):
        device.pybladerf_rx_transition_begin(
            0, 1_835_000_000, True, 1000)
    with pytest.raises(ValueError):
        device.pybladerf_rx_transition_begin(
            0, 1_835_000_000, 0, True)


def test_sync_rx_capture_close_rejects_tx_and_invalid_channel_before_native():
    device = PyBladerfDevice()
    samples = np.zeros(2, dtype=np.int16)
    metadata = pybladerf_metadata()
    for channel in (1, 3, 4, 255):
        with pytest.raises(ValueError):
            device.pybladerf_sync_rx_capture_close(
                channel, samples, 1, metadata, 100)


def test_channel_apis_reject_invalid_ids_before_native_calls():
    device = PyBladerfDevice()
    calls = (
        lambda channel: device.pybladerf_cancel_scheduled_retunes(channel),
        lambda channel: device.pybladerf_get_quick_tune(channel),
        lambda channel: device.pybladerf_get_gain(channel),
        lambda channel: device.pybladerf_set_frequency(channel, 1_835_000_000),
        lambda channel: device.pybladerf_set_correction(
            channel, pybladerf_correction.PYBLADERF_CORR_DCOFF_I, 0),
        lambda channel: device.pybladerf_get_correction(
            channel, pybladerf_correction.PYBLADERF_CORR_DCOFF_I),
        lambda channel: device.pybladerf_read_trigger(
            channel, pybladerf_trigger_signal.PYBLADERF_TRIGGER_J71_4),
        lambda channel: device.pybladerf_get_rf_port(channel),
        lambda channel: device.pybladerf_get_rfic_rssi(channel),
    )
    for channel in (-1, 4, 255, 0x100000000, 1.5, '1', False, True,
                    np.bool_(False), np.bool_(True)):
        for call in calls:
            with pytest.raises(ValueError):
                call(channel)


def test_enum_arguments_reject_boolean_coercion_before_native_calls():
    device = PyBladerfDevice()
    with pytest.raises(ValueError):
        pybladerf_log_set_verbosity(True)
    with pytest.raises(ValueError):
        device.pybladerf_get_channel_count(True)
    with pytest.raises(ValueError):
        device.pybladerf_set_gain_mode(0, True)
    with pytest.raises(ValueError):
        device.pybladerf_set_loopback(True)
    with pytest.raises(ValueError):
        device.pybladerf_set_rx_mux(True)
    with pytest.raises(ValueError):
        device.pybladerf_set_correction(0, True, 0)
    with pytest.raises(ValueError):
        device.pybladerf_sync_config(
            True, pybladerf_format.PYBLADERF_FORMAT_SC16_Q11,
            1, 1024, 1, 100)
    with pytest.raises(ValueError):
        device.pybladerf_sync_config(
            pybladerf_channel_layout.PYBLADERF_RX_X1,
            True, 1, 1024, 1, 100)
    with pytest.raises(ValueError):
        device.pybladerf_set_stream_timeout(True, 100)


def test_tx_profile_and_metadata_fields_reject_integer_wraparound():
    tune = pybladerf_quick_tune()
    with pytest.raises(ValueError):
        tune.freqsel = 0x100
    with pytest.raises(ValueError):
        tune.nint = -1

    rf_switch = pybladerf_rf_switch_config()
    with pytest.raises(ValueError):
        rf_switch.tx1_rfic_port = 0x100000000

    metadata = pybladerf_metadata()
    with pytest.raises(ValueError):
        metadata.timestamp = -1
    with pytest.raises(ValueError):
        metadata.flags = 0x100000000

    trigger = pybladerf_trigger()
    with pytest.raises(ValueError):
        trigger.channel = 0x100000000
    with pytest.raises(ValueError):
        trigger.options = 0x10000000000000000


def test_sync_rx_rejects_read_only_output_before_native_call():
    device = PyBladerfDevice()
    samples = np.zeros(2, dtype=np.int16)
    samples.flags.writeable = False

    with pytest.raises(ValueError, match="RX samples must be writable"):
        device.pybladerf_sync_rx(samples, 1)


def test_sync_rx_rejects_boolean_count_and_timeout_before_native_call():
    device = PyBladerfDevice()
    samples = np.zeros(2, dtype=np.int16)
    with pytest.raises(ValueError):
        device.pybladerf_sync_rx(samples, True)
    with pytest.raises(ValueError):
        device.pybladerf_sync_rx(samples, 2, timeout_ms=True)


def test_sync_rx_error_cleanup_clears_only_requested_iq_in_c_order():
    samples = np.full((6, 4), 7, dtype=np.int16)

    _clear_sync_rx_output(samples, 3)

    flat = samples.reshape(-1)
    assert np.all(flat[:6] == 0)
    assert np.all(flat[6:] == 7)


@pytest.mark.parametrize("result", [0, -18])
@pytest.mark.parametrize("operation", [
    "pybladerf_trigger_arm()",
    "pybladerf_trigger_fire()",
    "pybladerf_schedule_retune()",
    "pybladerf_cancel_scheduled_retunes()",
    "pybladerf_submit_stream_buffer()",
    "pybladerf_submit_stream_buffer_nb()",
])
def test_rf_configuration_dispatches_invalidation_before_result(result, operation):
    calls = []

    class Device:
        def pybladerf_dispatch_rf_events(self):
            calls.append("dispatch")

    if result == 0:
        _dispatch_rf_events_then_raise(Device(), operation, result)
        assert calls == ["dispatch"]
    else:
        with pytest.raises(PYBLADERF_ERR_WOULD_BLOCK) as exc_info:
            _dispatch_rf_events_then_raise(Device(), operation, result)
        assert calls == ["dispatch"]
        assert exc_info.value.code == result
        assert operation in str(exc_info.value)


def test_rx_transition_requirement_flags_are_named_and_composable():
    requirements = [
        RF_REQUIRE_PLL_LOCKED,
        RF_REQUIRE_ENSM_RX,
        RF_REQUIRE_DATAPATH_ARMED,
        RF_REQUIRE_EPOCH_VALID,
        RF_REQUIRE_BBPLL_LOCKED,
        RF_REQUIRE_FIRST_HOST_DATA,
        RF_REQUIRE_RX_X2_HOST_DATA,
    ]
    assert requirements == [1 << bit for bit in range(7)]
    assert len(set(requirements)) == len(requirements)
    assert (RF_REQUIRE_PLL_LOCKED | RF_REQUIRE_ENSM_RX |
            RF_REQUIRE_BBPLL_LOCKED | RF_REQUIRE_EPOCH_VALID) == 0x1B


def test_rf_invalidation_reason_names_cover_every_public_reason():
    # RX_DATA_INVALIDATED is event type 19 in the public libbladeRF API.
    reasons = [
        (RF_INVALIDATE_FREQUENCY, "frequency"),
        (RF_INVALIDATE_SAMPLE_RATE, "sample_rate"),
        (RF_INVALIDATE_BANDWIDTH, "bandwidth"),
        (RF_INVALIDATE_GAIN, "gain"),
        (RF_INVALIDATE_GAIN_MODE, "gain_mode"),
        (RF_INVALIDATE_RF_PORT, "rf_port"),
        (RF_INVALIDATE_CORRECTION, "correction"),
        (RF_INVALIDATE_RX_MUX, "rx_mux"),
        (RF_INVALIDATE_LOOPBACK, "loopback"),
        (RF_INVALIDATE_MODULE, "module"),
        (RF_INVALIDATE_RFIC_REG, "rfic_register"),
        (RF_INVALIDATE_RX_FIR, "rx_fir"),
        (RF_INVALIDATE_TX_FIR, "tx_fir"),
        (RF_INVALIDATE_CONFIG_GPIO, "config_gpio"),
        (RF_INVALIDATE_WISHBONE, "wishbone"),
        (RF_INVALIDATE_TRIGGER, "trigger"),
        (RF_INVALIDATE_FEATURE, "feature"),
        (RF_INVALIDATE_CLOCK, "clock"),
        (RF_INVALIDATE_STREAM_CONFIG, "stream_config"),
        (RF_INVALIDATE_TUNING_MODE, "tuning_mode"),
        (RF_INVALIDATE_DEVICE_RESET, "device_reset"),
        (RF_INVALIDATE_FPGA_RELOAD, "fpga_reload"),
        (RF_INVALIDATE_BOOTLOADER, "bootloader"),
        (RF_INVALIDATE_FPGA_RX_FAULT, "fpga_rx_fault"),
        (RF_INVALIDATE_FPGA_STATUS_UNAVAILABLE, "fpga_status_unavailable"),
        (RF_INVALIDATE_RFIC_PLL_UNLOCKED, "rfic_pll_unlocked"),
        (RF_INVALIDATE_RFIC_ENSM_NOT_RX, "rfic_ensm_not_rx"),
        (RF_INVALIDATE_RFIC_STATUS_UNAVAILABLE, "rfic_status_unavailable"),
        (RF_INVALIDATE_RFIC_BBPLL_UNLOCKED, "rfic_bbpll_unlocked"),
        (RF_INVALIDATE_FPGA_RX_LOSS_STATUS_UNAVAILABLE,
         "fpga_rx_loss_status_unavailable"),
        (RF_INVALIDATE_RX_CHANNEL_STATE_CHANGED, "rx_channel_state_changed"),
        (RF_INVALIDATE_RX_CHANNEL_STATUS_UNAVAILABLE,
         "rx_channel_status_unavailable"),
    ]
    assert len({flag for flag, _ in reasons}) == len(reasons)
    assert all(_rf_invalidation_reason(19, flag) == name
               for flag, name in reasons)
    assert _rf_invalidation_reason(20, RF_INVALIDATE_DEVICE_RESET) is None
    # Invalidation reasons occupy bits 28-30, reserved for channel
    # provenance on other event types. Never reinterpret those reason bits.
    assert _rf_invalidation_reason(19, RF_INVALIDATE_FEATURE) == "feature"
    assert _rf_event_validity_fields(19, RF_INVALIDATE_FEATURE) == RX_INVALID_FIELDS


def test_async_rx_metadata_snapshot_preserves_epoch_and_layout():
    metadata = _make_rx_callback_metadata(
        0x123456789, 0x12, 0x34, 512, 1, 7, 1, 3, 512)

    assert metadata == {
        "timestamp": 0x123456789,
        "flags": 0x12,
        "status": 0x34,
        "actual_count": 512,
        "rx_epoch_id": 7,
        "rx_epoch_id_valid": True,
        "rx_clipping_flags": 1,
        "layout": 3,
        "num_samples": 512,
    }
    assert "iq_valid" not in metadata


def test_async_rx_metadata_snapshot_marks_unavailable_epoch_explicitly():
    metadata = _make_rx_callback_metadata(42, 0, 0, 0, 0, 0, 0, 2, 0)

    assert metadata["rx_epoch_id"] is None
    assert metadata["rx_epoch_id_valid"] is False
    assert metadata["rx_clipping_flags"] == 0
    assert metadata["num_samples"] == 0
    assert "iq_valid" not in metadata


def test_dispatch_synthesizes_history_overrun_before_retained_events():
    retained = [
        {"event_name": "rx_data_invalidated", "flags": 1,
         "iq_valid": False},
        {"event_name": "rx_first_valid_host_data", "iq_valid": True,
         "rx_epoch_valid": True},
        {"event_name": "tx_link_valid", "tx_link_valid": True},
    ]
    received = []
    errors = []
    notifications = _dispatch_rf_event_batch(
        [received.append], errors,
        {"events": retained, "history_complete": False,
         "next_sequence": 69, "incomplete_reason": "history_overrun"},
        previous_cursor=4)

    assert [event["event_name"] for event in notifications] == [
        "rf_event_history_incomplete", "rx_data_invalidated",
        "rx_first_valid_host_data", "tx_link_valid"]
    assert notifications[0]["after_sequence"] == 4
    assert notifications[0]["observed_through_sequence"] == 69
    assert notifications[0]["history_complete"] is False
    assert notifications[0]["incomplete_reason"] == "history_overrun"
    assert notifications[0]["iq_valid"] is False
    assert notifications[0]["rx_epoch_valid"] is False
    assert notifications[0]["affected_rx_channels"] == ["RX1", "RX2"]
    assert notifications[0]["tx_link_valid"] is False
    assert notifications[0]["tx_valid"] is False
    assert notifications[0]["tx_rfic_state_valid"] is False
    assert notifications[0]["tx_frequency_valid"] is False
    assert notifications[0]["affected_tx_channels"] == ["TX1", "TX2"]
    assert notifications[2]["iq_valid"] is False
    assert notifications[2]["rx_epoch_valid"] is False
    assert notifications[2]["validity_untrusted"] is True
    assert notifications[3]["tx_link_valid"] is False
    assert notifications[3]["validity_untrusted"] is True
    assert received == notifications
    assert errors == [{"error": "RF event history incomplete",
                       "history_complete": False,
                       "incomplete_reason": "history_overrun"}]


def test_dispatch_reports_page_capacity_without_claiming_ring_overrun():
    received = []
    notifications = _dispatch_rf_event_batch(
        [received.append], [],
        {"events": [], "history_complete": False, "next_sequence": 64,
         "incomplete_reason": "page_capacity"}, previous_cursor=0)

    assert notifications[0]["event_name"] == "rf_event_history_incomplete"
    assert notifications[0]["incomplete_reason"] == "page_capacity"
    assert notifications[0]["iq_valid"] is False
    assert received == notifications


def test_dispatch_accepts_null_reason_for_complete_native_history():
    event = {"event_name": "rx_epoch_valid", "iq_valid": True}
    received = []
    errors = []
    notifications = _dispatch_rf_event_batch(
        [received.append], errors,
        {"events": [event], "history_complete": True,
         "next_sequence": 1, "incomplete_reason": None},
        previous_cursor=0)

    assert notifications == [event]
    assert received == [event]
    assert errors == []


def test_history_loss_taints_events_returned_from_native_history_query():
    retained = [
        {"event_name": "rx_first_valid_host_data", "iq_valid": True,
         "rx_epoch_valid": True},
        {"event_name": "tx_status_recovered", "tx_link_valid": True},
    ]

    assert _mark_rf_event_validity_untrusted(retained) is retained
    assert retained == [
        {"event_name": "rx_first_valid_host_data", "iq_valid": False,
         "rx_epoch_valid": False, "history_complete": False,
         "validity_untrusted": True},
        {"event_name": "tx_status_recovered", "tx_link_valid": False,
         "history_complete": False, "validity_untrusted": True},
    ]


def test_history_incomplete_notification_reaches_callbacks_and_records_errors():
    received = []
    errors = []

    def broken_callback(_event):
        raise RuntimeError("consumer failed")

    _dispatch_rf_event_batch(
        [received.append, broken_callback], errors,
        {"events": [], "history_complete": False, "next_sequence": 100,
         "incomplete_reason": "history_overrun"},
        previous_cursor=0)

    event = received[0]
    assert received == [event]
    assert len(errors) == 2
    assert errors[0] == {"error": "RF event history incomplete",
                         "history_complete": False,
                         "incomplete_reason": "history_overrun"}
    assert errors[1]["event"] == event
    assert "consumer failed" in errors[1]["error"]


def test_rx_event_batch_fences_iq_until_valid_host_data_resumes():
    assert _rx_delivery_revoked_after_events(False, [
        {"event_name": "rx_data_invalidated", "iq_valid": False},
        {"event_name": "rx_epoch_valid", "rx_epoch_valid": True,
         "iq_valid": False},
    ]) is True
    assert _rx_delivery_revoked_after_events(True, [
        {"event_name": "rx_first_valid_host_data", "iq_valid": True,
         "history_complete": True},
    ]) is False
    assert _rx_delivery_revoked_after_events(False, [
        {"event_name": "rx_data_resumed", "iq_valid": True},
        {"event_name": "rx_stream_overrun", "iq_valid": False},
    ]) is True


def test_untrusted_retained_host_data_cannot_reopen_rx_delivery():
    assert _rx_delivery_revoked_after_events(True, [
        {"event_name": "rx_first_valid_host_data", "iq_valid": False,
         "history_complete": False, "validity_untrusted": True},
    ]) is True


def test_any_rx_event_that_declares_invalid_iq_keeps_delivery_fenced():
    assert _rx_delivery_revoked_after_events(False, [
        {"event_name": "rx_datapath_armed", "iq_valid": False,
         "rx_epoch_valid": False},
    ]) is True
    assert _rx_delivery_revoked_after_events(False, [
        {"event_name": "rx_invalidation_channel", "iq_valid": False},
    ]) is True


def test_delayed_prior_epoch_diagnostics_do_not_revoke_current_epoch():
    current = (41, 12)
    events = [
        {"event_name": "rx_data_withheld", "transaction_id": 40,
         "epoch_id": 11, "iq_valid": False},
        {"event_name": "rx_stream_overrun", "transaction_id": 41,
         "epoch_id": 12, "iq_valid": False},
    ]

    current = _annotate_stale_rx_events(events, current)

    assert events[0]["stale_epoch"] is True
    assert "stale_epoch" not in events[1]
    assert current == (41, 12)
    assert _rx_delivery_revoked_after_events(False, [events[0]]) is False
    assert _rx_delivery_revoked_after_events(False, [events[1]]) is True


def test_unknown_source_provenance_remains_unconditional_but_unscoped():
    event = {
        "event_name": "rx_stream_overrun", "transaction_id": 0,
        "epoch_id": 0, "flags": RF_EVENT_F_SOURCE_PROVENANCE_UNKNOWN,
        "provenance_unknown": True, "iq_valid": False,
    }
    active = _annotate_stale_rx_events([event], (41, 12))

    assert "stale_epoch" not in event
    assert active == (41, 12)
    assert _rx_delivery_revoked_after_events(False, [event]) is True


def test_epoch_wrap_uses_transaction_id_to_classify_delayed_event():
    events = [{"event_name": "rx_data_invalidated", "transaction_id": 7,
               "epoch_id": 3, "iq_valid": False}]

    current = _annotate_stale_rx_events(events, (263, 3))

    assert events[0]["stale_epoch"] is True
    assert current == (263, 3)


def test_new_epoch_zero_replaces_old_identity_and_rejects_late_old_data():
    events = [
        {"event_name": "config_accepted", "transaction_id": 264,
         "epoch_id": 0},
        {"event_name": "rx_epoch_valid", "transaction_id": 264,
         "epoch_id": 0},
        {"event_name": "rx_data_withheld", "transaction_id": 263,
         "epoch_id": 255, "iq_valid": False},
    ]

    current = _annotate_stale_rx_events(events, (263, 255))

    assert "stale_epoch" not in events[0]
    assert "stale_epoch" not in events[1]
    assert events[2]["stale_epoch"] is True
    assert current == (264, 0, None)
    assert _rx_delivery_revoked_after_events(False, [events[2]]) is False


def test_epoch_zero_is_compared_as_a_real_epoch_id():
    events = [{"event_name": "rx_data_withheld", "transaction_id": 263,
               "epoch_id": 255, "iq_valid": False}]

    current = _annotate_stale_rx_events(events, (263, 0))

    assert events[0]["stale_epoch"] is True
    assert current == (263, 0)


def test_current_epoch_packets_before_fpga_boundary_are_stale():
    events = [
        {"event_name": "rx_epoch_valid", "transaction_id": 13,
         "epoch_id": 0, "fpga_timestamp": 100,
         "fpga_timestamp_valid": True},
        {"event_name": "rx_data_withheld", "transaction_id": 13,
         "epoch_id": 0, "fpga_timestamp": 99,
         "fpga_timestamp_valid": True, "iq_valid": False},
    ]

    current = _annotate_stale_rx_events(events, None)

    assert events[1]["stale_epoch"] is True
    assert current == (13, 0, 100)


def test_fpga_timestamp_boundary_comparison_handles_wrap():
    events = [
        {"event_name": "rx_epoch_valid", "transaction_id": 14,
         "epoch_id": 7, "fpga_timestamp": (1 << 64) - 4,
         "fpga_timestamp_valid": True},
        {"event_name": "rx_data_withheld", "transaction_id": 14,
         "epoch_id": 7, "fpga_timestamp": 2,
         "fpga_timestamp_valid": True, "iq_valid": False},
    ]

    current = _annotate_stale_rx_events(events, None)

    assert "stale_epoch" not in events[1]
    assert current == (14, 7, (1 << 64) - 4)


def test_incomplete_event_history_is_never_hidden_as_stale():
    events = [{"event_name": "rx_data_invalidated", "transaction_id": 7,
               "epoch_id": 3, "iq_valid": False,
               "validity_untrusted": True, "history_complete": False}]

    current = _annotate_stale_rx_events(events, (263, 3))

    assert "stale_epoch" not in events[0]
    assert current is None
    assert _rx_delivery_revoked_after_events(False, events) is True


def test_incomplete_batch_discards_previous_epoch_identity():
    events = [{"event_name": "rx_data_invalidated", "transaction_id": 7,
               "epoch_id": 3, "iq_valid": False}]

    current = _annotate_stale_rx_events(
        events, (263, 3), history_complete=False)

    assert "stale_epoch" not in events[0]
    assert current is None


def test_rf_event_dispatch_contains_base_exception_and_continues_batch():
    received = []
    errors = []

    def interrupt_callback(_event):
        raise KeyboardInterrupt("subscriber interrupted")

    event = {"event_name": "rx_data_invalidated", "iq_valid": False}
    _dispatch_rf_event_batch(
        [interrupt_callback, received.append], errors,
        {"events": [event], "history_complete": True, "next_sequence": 1},
        previous_cursor=0)

    assert received == [event]
    assert len(errors) == 1
    assert errors[0]["event"] == event
    assert "subscriber interrupted" in errors[0]["error"]


def test_callback_error_generation_survives_concurrent_history_clear():
    errors = _RFEventCallbackErrors()
    before = errors.generation
    errors.append({"error": "subscriber failed"})

    # A concurrent diagnostic reader may clear the retained history before
    # the dispatcher checks whether this batch had callback failures.
    errors.clear()

    assert errors == []
    assert errors.generation != before


def test_callback_cannot_mutate_validity_event_seen_by_dispatcher_or_observers():
    observed = []
    errors = []
    event = {
        "event_name": "rx_data_invalidated",
        "iq_valid": False,
        "rx_epoch_valid": False,
        "affected_rx_channels": ["RX1", "RX2"],
    }

    def mutating_callback(payload):
        payload["event_name"] = "rx_first_valid_host_data"
        payload["iq_valid"] = True
        payload["rx_epoch_valid"] = True
        payload["affected_rx_channels"].clear()

    _dispatch_rf_event_batch(
        [mutating_callback, observed.append], errors,
        {"events": [event], "history_complete": True, "next_sequence": 1},
        previous_cursor=0)

    assert observed == [event]
    assert event["event_name"] == "rx_data_invalidated"
    assert _rx_delivery_revoked_after_events(False, [event]) is True
    assert errors == []


def test_callback_registration_keeps_stale_cursor_until_loss_is_notified():
    tail = {"next_sequence": 100, "history_complete": False}
    assert _rf_event_registration_cursor(4, tail) == 4
    assert _rf_event_registration_cursor(
        4, {"next_sequence": 100, "history_complete": True}) == 100


def test_dispatch_without_subscribers_does_not_consume_native_history():
    # An unopened wrapper has no C device. Dispatch must return before asking
    # libbladeRF for events when no subscriber exists, leaving its ring
    # available to an explicit rf_events_since() query later.
    device = PyBladerfDevice()
    device.pybladerf_dispatch_rf_events()


def test_async_rx_delivery_lock_orders_invalidation_after_iq_callback():
    lock = threading.RLock()
    waiting = threading.Event()
    invalidation_dispatched = threading.Event()

    def dispatch_invalidation():
        waiting.set()
        with lock:
            invalidation_dispatched.set()

    admitted = _begin_rx_data_delivery(
        lock, lambda: True, lambda: None, lambda: None,
        lambda: False, lambda: None)
    assert admitted is True

    poller = threading.Thread(target=dispatch_invalidation)
    poller.start()
    try:
        assert waiting.wait(timeout=1)
        # Models the Cython buffer copy and application callback.
        assert not invalidation_dispatched.is_set()
    finally:
        lock.release()
        poller.join(timeout=1)
    assert not poller.is_alive()
    assert invalidation_dispatched.is_set()


def test_async_rx_delivery_rechecks_and_releases_on_pending_invalidation():
    lock = threading.Lock()
    withheld = []

    admitted = _begin_rx_data_delivery(
        lock, lambda: True, lambda: None, lambda: None,
        lambda: True, lambda: withheld.append(True))

    assert admitted is False
    assert withheld == [True]
    assert lock.acquire(blocking=False)
    lock.release()


def test_reentrant_event_drain_marks_invalidation_pending_and_rejects_iq():
    may_dispatch, pending = _rf_event_dispatch_request(dispatching=True)
    assert may_dispatch is False
    assert pending is True

    lock = threading.RLock()
    deferred = []
    withheld = []
    admitted = _begin_rx_data_delivery(
        lock, lambda: may_dispatch, lambda: deferred.append(True),
        lambda: None, lambda: False, lambda: withheld.append(True))

    assert admitted is False
    assert deferred == [True]
    assert withheld == []
    assert lock.acquire(blocking=False)
    lock.release()


def test_event_poller_delivers_while_caller_is_blocked():
    delivered = threading.Event()

    class PollTarget:
        def dispatch(self):
            delivered.set()

    target = PollTarget()

    class Dispatcher:
        def pybladerf_dispatch_rf_events(self):
            target.dispatch()

    dispatcher = Dispatcher()
    stop = threading.Event()
    poller = threading.Thread(
        target=_rf_event_poll_loop,
        args=(stop, weakref.ref(dispatcher), 0.005),
        daemon=True,
    )
    poller.start()
    try:
        # The calling thread does no wrapper API work while the poller runs.
        assert delivered.wait(0.5)
    finally:
        stop.set()
        poller.join(timeout=1)
    assert not poller.is_alive()


def test_device_close_rejects_live_async_streams_and_creation():
    with pytest.raises(RuntimeError, match='deinitialize all async'):
        _require_no_async_streams(1, 0)
    with pytest.raises(RuntimeError, match='deinitialize all async'):
        _require_no_async_streams(0, 1)
    _require_no_async_streams(0, 0)


def test_close_is_rejected_from_event_poller_callback_thread():
    poller_thread = threading.current_thread()
    with pytest.raises(RuntimeError, match="cannot run from an RF event callback"):
        _reject_rf_event_poller_close(poller_thread, poller_thread)
    _reject_rf_event_poller_close(object(), poller_thread)


def test_close_is_rejected_from_any_rf_event_dispatch_thread():
    current_thread_id = threading.get_ident()
    with pytest.raises(RuntimeError, match="cannot run from an RF event callback"):
        _reject_rf_event_callback_close(current_thread_id,
                                        current_thread_id)
    _reject_rf_event_callback_close(current_thread_id + 1,
                                    current_thread_id)
    _reject_rf_event_callback_close(None, current_thread_id)


def test_poller_start_failure_invokes_fail_closed_handler():
    class FailedStart:
        def start(self):
            raise RuntimeError("thread resources unavailable")

    failures = []
    with pytest.raises(RuntimeError, match="thread resources unavailable"):
        _start_rf_event_poller(FailedStart(), failures.append)
    assert len(failures) == 1
    assert isinstance(failures[0], RuntimeError)


def test_failed_poller_start_rolls_back_only_its_callback_registration():
    first = lambda: None
    second = lambda: None
    callbacks = [first, second, first]

    assert _remove_last_rf_event_callback(callbacks, first)
    assert callbacks == [first, second]
    assert not _remove_last_rf_event_callback(callbacks, object())


@pytest.mark.parametrize("failure", [
    OSError("temporary native event read failure"),
    KeyboardInterrupt("poll callback interrupted"),
])
def test_event_poller_reports_transient_failure_and_recovers(failure):
    delivered = threading.Event()
    notifications = []
    failures = []
    revoked = []

    class Dispatcher:
        calls = 0

        def pybladerf_dispatch_rf_events(self):
            self.calls += 1
            if self.calls == 1:
                raise failure
            delivered.set()

        def _record_rf_event_poller_error(self, exc):
            failures.append(repr(exc))
            new_revoked, notification = _make_rf_event_poller_failure(
                False, exc, [])
            revoked.append(new_revoked)
            notifications.append(notification)

    dispatcher = Dispatcher()
    stop = threading.Event()
    poller = threading.Thread(
        target=_rf_event_poll_loop,
        args=(stop, weakref.ref(dispatcher), 0.005),
        daemon=True,
    )
    poller.start()
    try:
        assert delivered.wait(0.5)
    finally:
        stop.set()
        poller.join(timeout=1)
    assert not poller.is_alive()
    assert dispatcher.calls >= 2
    assert failures == [repr(failure)]
    assert revoked == [True]
    assert notifications == [{
        "host_monotonic_ns": None,
        "fpga_timestamp": None,
        "transaction_id": 0,
        "epoch_id": 0,
        "requested_rx_lo_hz": None,
        "readback_rx_lo_hz": None,
        "rfic_status": 0,
        "fpga_state": None,
        "event_type": None,
        "event_name": "rf_event_poller_error",
        "flags": 0,
        "error_code": None,
        "iq_valid": False,
        "rx_epoch_valid": False,
        "affected_rx_channels": ["RX1", "RX2"],
        "tx_link_valid": False,
        "tx_valid": False,
        "tx_rfic_state_valid": False,
        "tx_frequency_valid": False,
        "affected_tx_channels": ["TX1", "TX2"],
        "history_complete": False,
        "detail": repr(failure),
    }]


def test_device_supports_weak_reference_for_poller_lifetime():
    device = PyBladerfDevice()
    assert weakref.ref(device)() is device


def test_async_rx_withheld_notification_is_explicit_and_invalid():
    received = []
    errors = []
    withheld = _dispatch_rx_data_withheld([received.append], errors, False)
    withheld = _dispatch_rx_data_withheld([received.append], errors, withheld)
    assert len(received) == 1
    event = received[0]
    assert event["event_name"] == "rx_data_withheld"
    assert event["iq_valid"] is False
    assert "tx_link_valid" not in event
    assert event["transaction_id"] == 0
    assert errors == []
    assert _dispatch_rx_data_withheld([received.append], errors, False)
    assert len(received) == 2


def test_unsupported_format_has_public_event_name():
    assert _rf_event_name(9) == "rx_epoch_valid"
    assert _rf_event_name(13) == "rx_first_valid_host_data"
    assert _rf_event_name(21) == "rx_format_unsupported"
    assert _rf_event_name(22) == "rx_data_withheld"
    assert _rf_event_name(23) == "rx_epoch_abort_failed"
    assert _rf_event_name(24) == "rx_data_resumed"
    assert _rf_event_name(25) == "rx_bbpll_locked"


def test_rx_scheduled_retune_diagnostics_do_not_revoke_a_new_epoch():
    assert _rf_event_name(48) == "rx_retune_failed"
    assert _rf_event_validity_fields(48, 7) == {
        "rx_retune_failure_count": 7,
    }
    assert _rf_event_name(49) == "rx_retune_status_unavailable"
    assert _rf_event_validity_fields(49, 0) == {
        "rx_retune_status_available": False,
    }
    certified = [
        {"event_name": "rx_epoch_valid", "rx_epoch_valid": True,
         "iq_valid": False},
        {"event_name": "rx_first_valid_host_data", "iq_valid": True},
        {"event_name": "rx_retune_failed", "rx_retune_failure_count": 7},
        {"event_name": "rx_retune_status_unavailable",
         "rx_retune_status_available": False},
    ]
    assert _rx_delivery_revoked_after_events(False, certified) is False


def test_async_transport_overrun_exposes_unknown_source_provenance():
    fields = _rf_event_validity_fields(
        20, RF_EVENT_F_SOURCE_PROVENANCE_UNKNOWN)
    assert fields["source_provenance"] == "unknown"
    assert fields["provenance_unknown"] is True
    assert fields["iq_valid"] is False
    withheld = _rf_event_validity_fields(
        22, RF_WITHHELD_USB_OVERFLOW |
        RF_EVENT_F_SOURCE_PROVENANCE_UNKNOWN)
    assert withheld["withheld_reason"] == "usb_overflow"
    assert withheld["provenance_unknown"] is True


def test_invalidation_channel_context_is_a_distinct_invalid_event():
    assert _rf_event_name(27) == "rx_invalidation_channel"
    assert _rf_event_validity_fields(
        27, RF_EVENT_F_TRANSITION_CHANNEL_VALID | RF_EVENT_F_TRANSITION_RX2) == {
            **RX_INVALID_FIELDS,
            "transition_channel": "RX2",
            "invalidation_context": True,
        }

    invalidation = {
        "event_name": "rx_data_invalidated", "epoch_id": 12,
        "host_monotonic_ns": 345,
    }
    context = {
        "event_name": "rx_invalidation_channel", "epoch_id": 12,
        "host_monotonic_ns": 345, "transition_channel": "RX2",
    }
    unmatched = {
        "event_name": "rx_data_invalidated", "epoch_id": 13,
        "host_monotonic_ns": 345,
    }
    events = _correlate_rx_invalidation_channel(
        [invalidation, context, unmatched])
    assert events[0]["transition_channel"] == "RX2"
    assert "transition_channel" not in events[2]


def test_rx_epoch_invalidation_events_revoke_epoch_certificate():
    for event_type in (8, 19, 25, 28):
        fields = _rf_event_validity_fields(event_type, 0)
        assert fields["iq_valid"] is False
        assert fields["rx_epoch_valid"] is False


def test_timestamp_discontinuity_reason_is_public():
    assert RF_WITHHELD_TIMESTAMP_DISCONTINUITY == 1 << 2
    assert RF_WITHHELD_RX_CHANNEL_SELECTION == 1 << 9
    assert _rf_event_validity_fields(
        22, RF_WITHHELD_RX_CHANNEL_SELECTION |
        RF_EVENT_F_TRANSITION_CHANNEL_VALID | RF_EVENT_F_TRANSITION_RX2 |
        RF_EVENT_F_FPGA_TIMESTAMP_VALID) == {
            **RX_INVALID_FIELDS,
            "transition_channel": "RX2",
            "withheld_reason": "rx_channel_selection",
            "fpga_timestamp_valid": True,
        }
    assert _rf_event_validity_fields(
        22, RF_WITHHELD_SHORT_TRANSFER |
        RF_EVENT_F_TRANSITION_CHANNEL_VALID) == {
            **RX_INVALID_FIELDS,
            "transition_channel": "RX1",
            "withheld_reason": "short_transfer",
        }
    assert _rf_event_validity_fields(22, RF_WITHHELD_TIMESTAMP_DISCONTINUITY) == {
        **RX_INVALID_FIELDS,
        "withheld_reason": "timestamp_discontinuity",
    }
    assert _rf_event_validity_fields(22, RF_WITHHELD_SHORT_TRANSFER) == {
        **RX_INVALID_FIELDS,
        "withheld_reason": "short_transfer",
    }
    timestamped_withheld = _rf_event_validity_fields(
        22, RF_WITHHELD_SHORT_TRANSFER | RF_EVENT_F_FPGA_TIMESTAMP_VALID)
    assert timestamped_withheld == {
        **RX_INVALID_FIELDS,
        "withheld_reason": "short_transfer",
        "fpga_timestamp_valid": True,
    }
    assert _rf_event_validity_fields(
            24, RF_EVENT_F_FPGA_TIMESTAMP_VALID) == {
                "iq_valid": True, "rx_epoch_valid": True,
                "rx_layout": "RX_X1",
                "fpga_timestamp_valid": True,
        }
    for event_type in (13, 24):
        assert _rf_event_validity_fields(
            event_type,
            RF_EVENT_F_FPGA_TIMESTAMP_VALID | PYBLADERF_META_STATUS_OVERRUN,
        ) == {
            **RX_INVALID_FIELDS,
            "rx_layout": "RX_X1",
            "fpga_timestamp_valid": True,
            "overrun_source": "metadata_status",
        }
    assert _rf_event_validity_fields(22, RF_WITHHELD_USB_OVERFLOW) == {
        **RX_INVALID_FIELDS,
        "withheld_reason": "usb_overflow",
    }
    for reason, name in [
        (RF_WITHHELD_USB_TRANSFER_ERROR, "usb_transfer_error"),
        (RF_WITHHELD_USB_TIMEOUT, "usb_timeout"),
        (RF_WITHHELD_SYNC_TIMEOUT, "sync_timeout"),
        (RF_WITHHELD_DEVICE_LOST, "device_lost"),
    ]:
        assert _rf_event_validity_fields(22, reason) == {
            **RX_INVALID_FIELDS,
            "withheld_reason": name,
        }


def test_native_rx_integrity_events_explicitly_mark_iq_invalid():
    # Public RF event IDs 0..29 cover transition, data-validity, and
    # transport-integrity events. Every known event is explicit: only the
    # first or resumed host-validated META packet can set iq_valid=True.
    for event_type in set(range(30)) - {9, 13, 19, 20, 22, 24, 27, 28, 29}:
        assert _rf_event_validity_fields(event_type, 0) == {
            **RX_INVALID_FIELDS,
        }
    assert _rf_event_validity_fields(19, RF_INVALIDATE_BANDWIDTH) == {
        **RX_INVALID_FIELDS,
    }
    assert _rf_event_validity_fields(9, 0) == {
        **RX_INVALID_FIELDS, "rx_epoch_valid": True,
    }
    assert _rf_event_validity_fields(13, 0) == {
        "iq_valid": True, "rx_layout": "RX_X1", "rx_epoch_valid": True,
    }
    assert _rf_event_validity_fields(24, 0) == {
        "iq_valid": True, "rx_layout": "RX_X1", "rx_epoch_valid": True,
    }
    assert _rf_event_validity_fields(13, RF_EVENT_F_RX_X2_LAYOUT) == {
        "iq_valid": True, "rx_layout": "RX_X2", "rx_epoch_valid": True,
    }
    assert _rf_event_validity_fields(
            13, RF_EVENT_F_TRANSITION_CHANNEL_VALID) == {
                "iq_valid": True, "rx_layout": "RX_X1", "rx_epoch_valid": True,
                "transition_channel": "RX1",
        }
    assert _rf_event_validity_fields(
            13, RF_EVENT_F_RX_X2_LAYOUT | RF_EVENT_F_TRANSITION_CHANNEL_VALID |
            RF_EVENT_F_TRANSITION_RX2) == {
                "iq_valid": True, "rx_layout": "RX_X2",
                "transition_channel": "RX2", "rx_epoch_valid": True,
        }
    assert _rf_event_validity_fields(
        24, RF_EVENT_F_RX_X2_LAYOUT | RF_EVENT_F_TRANSITION_CHANNEL_VALID |
        PYBLADERF_META_STATUS_OVERRUN) == {
            **RX_INVALID_FIELDS, "rx_layout": "RX_X2",
            "transition_channel": "RX1",
            "overrun_source": "metadata_status",
        }
    assert _rf_event_validity_fields(25, 0) == RX_INVALID_FIELDS
    assert _rf_event_validity_fields(26, 0) == RX_INVALID_FIELDS
    assert _rf_event_name(26) == "rx_layout_unsupported"
    assert _rf_event_validity_fields(
        29, (1 << 31) | RF_EVENT_F_RX_CLIPPING_RX1) == {
        "fpga_timestamp_valid": True,
        "adc_clipped_channels": ["RX1"], "iq_quality_degraded": True,
        "iq_valid": True, "rx_epoch_valid": True,
    }
    assert _rf_event_validity_fields(
        29, (1 << 31) | RF_EVENT_F_RX_CLIPPING_RX2) == {
        "fpga_timestamp_valid": True,
        "adc_clipped_channels": ["RX2"], "iq_quality_degraded": True,
        "iq_valid": True, "rx_epoch_valid": True,
    }
    assert _rf_event_validity_fields(
        29, (1 << 31) | RF_EVENT_F_RX_CLIPPING_RX1 |
        RF_EVENT_F_RX_CLIPPING_RX2) == {
        "fpga_timestamp_valid": True,
        "adc_clipped_channels": ["RX1", "RX2"],
        "iq_quality_degraded": True, "iq_valid": True,
        "rx_epoch_valid": True,
    }
    assert _rf_event_name(29) == "rx_adc_clipping"
    assert _rf_event_validity_fields(
        21, RF_EVENT_F_TRANSITION_CHANNEL_VALID | RF_EVENT_F_TRANSITION_RX2) == {
            **RX_INVALID_FIELDS, "transition_channel": "RX2",
        }
    assert _rf_event_validity_fields(
        26, RF_EVENT_F_TRANSITION_CHANNEL_VALID) == {
            **RX_INVALID_FIELDS, "transition_channel": "RX1",
        }
    assert _rf_event_validity_fields(20, 0) == {
        **RX_INVALID_FIELDS, "overrun_source": "host_stream_integrity",
    }
    assert _rf_event_validity_fields(20, RF_STREAM_STATUS_FPGA_RX_LOSS) == {
        **RX_INVALID_FIELDS, "overrun_source": "fpga_rx_loss_counter",
    }
    assert _rf_event_validity_fields(
        20, RF_STREAM_STATUS_ASYNC_USB |
        RF_EVENT_F_TRANSITION_CHANNEL_VALID) == {
            **RX_INVALID_FIELDS,
            "transition_channel": "RX1",
            "overrun_source": "async_usb_transport",
        }
    assert _rf_event_validity_fields(
        20, RF_STREAM_STATUS_FPGA_RX_LOSS |
        RF_EVENT_F_TRANSITION_CHANNEL_VALID | RF_EVENT_F_TRANSITION_RX2) == {
            **RX_INVALID_FIELDS,
            "transition_channel": "RX2",
            "overrun_source": "fpga_rx_loss_counter",
        }
    assert _rf_event_validity_fields(
        9, RF_EVENT_F_TRANSITION_CHANNEL_VALID | RF_EVENT_F_TRANSITION_RX2) == {
            **RX_INVALID_FIELDS,
            "transition_channel": "RX2",
            "rx_epoch_valid": True,
        }
    assert _rf_event_validity_fields(20, RF_STREAM_STATUS_SYNC_RX_QUEUE) == {
        **RX_INVALID_FIELDS, "overrun_source": "sync_rx_queue",
    }
    assert _rf_event_validity_fields(
        20, RF_STREAM_STATUS_SYNC_RX_QUEUE |
        RF_STREAM_STATUS_SYNC_RX_RING_FULL) == {
            **RX_INVALID_FIELDS,
            "overrun_source": "sync_rx_queue",
            "overrun_detail": "sync_rx_ring_full",
        }
    assert _rf_event_validity_fields(
        20, RF_STREAM_STATUS_SYNC_RX_QUEUE |
        RF_STREAM_STATUS_SYNC_RX_REORDER) == {
            **RX_INVALID_FIELDS,
            "overrun_source": "sync_rx_queue",
            "overrun_detail": "sync_rx_reorder_window",
        }
    assert _rf_event_validity_fields(
        20, RF_STREAM_STATUS_SYNC_RX_QUEUE |
        RF_STREAM_STATUS_SYNC_RX_SEQUENCE_TRACKER) == {
            **RX_INVALID_FIELDS,
            "overrun_source": "sync_rx_queue",
            "overrun_detail": "sync_rx_sequence_tracker_full",
        }
    assert _rf_event_validity_fields(20, RF_STREAM_STATUS_ASYNC_USB) == {
        **RX_INVALID_FIELDS, "overrun_source": "async_usb_transport",
    }
    assert _rf_event_validity_fields(
        20, RF_STREAM_STATUS_TIMESTAMP_DISCONTINUITY) == {
            **RX_INVALID_FIELDS,
            "overrun_source": "timestamp_discontinuity",
        }
    assert _rf_event_validity_fields(
        20, RF_STREAM_STATUS_RUNTIME_STATE_FAULT) == {
            **RX_INVALID_FIELDS, "overrun_source": "runtime_state_fault",
        }
    assert _rf_event_validity_fields(
        20, RF_STREAM_STATUS_SYNC_RX_QUEUE | RF_STREAM_STATUS_ASYNC_USB) == {
            **RX_INVALID_FIELDS,
            "overrun_source": ["sync_rx_queue", "async_usb_transport"],
        }
    assert _rf_event_validity_fields(22, RF_WITHHELD_USB_TIMEOUT) == {
        **RX_INVALID_FIELDS,
        "withheld_reason": "usb_timeout",
    }
    assert _rf_event_validity_fields(27, 0) == {
        **RX_INVALID_FIELDS,
        "invalidation_context": True,
    }
    assert _rf_event_validity_fields(
        0x7fffffff, RF_EVENT_F_FPGA_TIMESTAMP_VALID) == {
            **RX_INVALID_FIELDS,
            "rx_epoch_valid": False,
            "tx_link_valid": False,
        "tx_valid": False,
        "tx_rfic_state_valid": False,
        "tx_frequency_valid": False,
            "affected_tx_channels": ["TX1", "TX2"],
            "event_type_unknown": True,
            "fpga_timestamp_valid": True,
        }


def test_fpga_fault_event_exposes_coherent_cause_snapshot():
    causes = (RF_FPGA_RX_FAULT_CAUSES_VALID |
              RF_FPGA_RX_FAULT_GPIF_TIMEOUT |
              RF_FPGA_RX_FAULT_FIFO_ABORT)
    assert _rf_event_validity_fields(
        19, RF_INVALIDATE_FPGA_RX_FAULT, causes
    ) == {
        **RX_INVALID_FIELDS,
        "rx_epoch_valid": False,
        "fpga_rx_fault_causes": ["gpif_timeout", "fifo_abort"],
    }


def test_lo_pll_calibration_and_nios_intermediate_events_are_invalid():
    # These are all observed before FPGA epoch admission or host META
    # validation and must not leave validity implicit in Python callbacks.
    for event_type in (0, 1, 2, 3, 4, 5, 6, 11, 12, 14, 16, 17, 18):
        assert _rf_event_validity_fields(event_type, 0) == {
            **RX_INVALID_FIELDS,
        }
    assert _rf_event_name(5) == "rx_rfdc_cal_done"
    assert _rf_event_name(2) == "rx_pll_locked"
    assert _rf_event_name(3) == "ensm_rx"
    assert _rf_event_name(9) == "rx_epoch_valid"
    assert _rf_event_name(13) == "rx_first_valid_host_data"
    assert RF_REQUIRE_RX_RFDC_CAL_DONE == 1 << 7


@pytest.mark.parametrize(("event_type", "event_name"), [
    (30, "tx_link_valid"),
    (31, "tx_underrun"),
    (32, "tx_link_fault"),
    (33, "tx_status_unavailable"),
    (34, "tx_stream_stopped"),
    (35, "tx_counter_reset"),
    (36, "tx_status_recovered"),
    (37, "tx_epoch_invalid"),
    (38, "tx_transport_error"),
    (39, "tx_rfic_state_valid"),
    (40, "tx_rfic_state_invalid"),
    (41, "tx_retune_failed"),
    (42, "tx_retune_pending"),
    (43, "tx_retune_applied"),
    (44, "tx_retune_completion_lost"),
    (45, "tx_retune_valid"),
    (46, "tx_frequency_invalid"),
    (47, "tx_configuration_invalid"),
])
def test_tx_events_report_tx_state_without_invalidating_rx(event_type, event_name):
    assert _rf_event_name(event_type) == event_name
    fields = _rf_event_validity_fields(
        event_type, 0x12345678, 0x9abcdef0, 37)
    assert "iq_valid" not in fields
    assert "affected_rx_channels" not in fields
    assert fields["affected_tx_channels"] == ["TX1", "TX2"]
    assert fields["tx_epoch_id"] == 37
    if event_type not in (39, 40, 41, 42, 43, 44, 45, 46, 47):
        assert fields["tx_link_valid"] is (event_type in (30, 36))
    if event_type == 30:
        assert fields["tx_rfic_state_valid"] is False
        assert fields["tx_valid"] is False
    if event_type in (33, 34, 37):
        assert fields["tx_rfic_state_valid"] is False
        assert fields["tx_valid"] is False
    if event_type in (33, 40, 47):
        assert fields["tx_frequency_valid"] is False
    if event_type == 41:
        assert "tx_link_valid" not in fields
        assert fields["tx_rfic_state_valid"] is False
        assert fields["tx_valid"] is False
        assert fields["tx_retune_failure_count"] == 0x12345678
    if event_type in (42, 44, 46, 47):
        assert fields["tx_frequency_valid"] is False
        assert fields["tx_valid"] is False
    if event_type == 43:
        assert fields["tx_frequency_valid"] is False
        assert fields["tx_valid"] is False
        assert "tx_link_valid" not in fields
        assert fields["tx_rfic_state_valid"] is False
    if event_type == 45:
        assert fields["tx_frequency_valid"] is True
        assert "tx_valid" not in fields
        assert "tx_link_valid" not in fields
        assert "tx_rfic_state_valid" not in fields
    if event_type == 36:
        assert fields["tx_rfic_state_valid"] is True
        assert fields["tx_valid"] is True
    elif event_type == 39:
        assert fields["tx_rfic_state_valid"] is True
        assert "tx_valid" not in fields
    elif event_type in (42, 43, 44, 46, 47):
        assert fields["tx_rfic_state_valid"] is False
        assert fields["tx_valid"] is False
    elif event_type in (31, 32, 35, 38):
        assert "tx_rfic_state_valid" not in fields
        assert fields["tx_valid"] is False
    elif event_type == 45:
        assert "tx_rfic_state_valid" not in fields
        assert "tx_valid" not in fields
    elif event_type == 41:
        assert fields["tx_rfic_state_valid"] is False
        assert fields["tx_valid"] is False
    else:
        assert fields["tx_rfic_state_valid"] is False
        assert fields["tx_valid"] is False
    if event_type == 47:
        assert "tx_link_valid" not in fields


def test_tx_retune_completion_lost_preserves_frequency_provenance():
    # Completion loss is an invalid event, but its requested frequency and
    # any available readback still identify which queued tune was lost.
    assert _rf_event_frequency_fields(44, 1_835_000_000, 1_836_000_000) == {
        "requested_tx_lo_hz": 1_835_000_000,
        "readback_tx_lo_hz": 1_836_000_000,
    }
    assert _rf_event_frequency_fields(44, 1_835_000_000, 0) == {
        "requested_tx_lo_hz": 1_835_000_000,
        "readback_tx_lo_hz": None,
    }


def test_tx_underrun_preserves_full_cumulative_counter():
    count = 0x9abcdef012345678
    fields = _rf_event_validity_fields(31, count & 0xffffffff,
                                       count >> 32)
    assert fields["tx_loss_event_count"] == count


def test_tx_retune_frequency_validity_requires_rf_lock_confirmation():
    assert _rf_event_validity_fields(43, 0)["tx_frequency_valid"] is False
    assert _rf_event_validity_fields(45, 0)["tx_frequency_valid"] is True
    assert _rf_event_validity_fields(46, 0)["tx_frequency_valid"] is False


def test_rx_data_withheld_does_not_revoke_tx_validity():
    received = []
    _dispatch_rx_data_withheld([received.append], [], False)
    assert "tx_link_valid" not in received[0]


def test_incomplete_event_history_revokes_tx_rfic_validity():
    event = {
        "event_name": "tx_rfic_state_valid",
        "tx_rfic_state_valid": True,
        "tx_valid": True,
        "tx_link_valid": True,
        "tx_frequency_valid": True,
    }
    marked = _mark_rf_event_validity_untrusted([event])
    assert marked[0]["tx_rfic_state_valid"] is False
    assert marked[0]["tx_valid"] is False
    assert marked[0]["tx_link_valid"] is False
    assert marked[0]["tx_frequency_valid"] is False


def test_event_history_incomplete_notification_revokes_tx_rfic_certificate():
    notifications = _rf_event_notifications(
        [], False, 12, 99, "history_overrun")
    assert len(notifications) == 1
    assert notifications[0]["event_name"] == "rf_event_history_incomplete"
    assert notifications[0]["incomplete_reason"] == "history_overrun"
    assert notifications[0]["tx_link_valid"] is False
    assert notifications[0]["tx_valid"] is False
    assert notifications[0]["tx_rfic_state_valid"] is False
    assert notifications[0]["tx_frequency_valid"] is False
