# MIT License

# Copyright (c) 2024-2025 GvozdevLeonid

# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:

# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.

# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.

# distutils: language = c++
# cython: language_level = 3str
# cython: freethreading_compatible = True
from python_bladerf import __version__
from libc.stdint cimport uint8_t, int16_t, uint16_t, int32_t, uint32_t, uint64_t, uintptr_t
from libc.string cimport memcpy, memset, strncpy
from cpython cimport Py_INCREF, Py_DECREF
from typing import Any, Callable, Self
from libc.stdlib cimport malloc, free
from libcpp cimport bool as c_bool
from enum import IntEnum
from copy import deepcopy
from ctypes import c_int
from . cimport cbladerf
import numpy as np
import threading
import weakref
cimport cython

include "../../build/wrapper_build_identity.pxi"

IF ANDROID:
    from .__android import get_bladerf_device_list


cdef dict global_callbacks = {}


def pybladerf_wrapper_source_identity() -> str:
    """Identify the Cython wrapper source inputs embedded at build time."""
    return WRAPPER_SOURCE_ID


def _is_integer_value(value) -> bool:
    return (not isinstance(value, (bool, np.bool_)) and
            isinstance(value, (int, np.integer)))


def _reject_boolean_enum(value, name: str):
    if isinstance(value, (bool, np.bool_)):
        raise ValueError(f'{name} must be an enum value, not bool')
    return value


def _validate_integer_range(value, minimum: int, maximum: int,
                            name: str) -> int:
    if not _is_integer_value(value) or \
            value < minimum or value > maximum:
        raise ValueError(f'{name} must be in [{minimum}, {maximum}]')
    return int(value)


def _rf_event_poll_loop(stop_event, device_ref, interval_s: float) -> None:
    """Deliver native RF events while another wrapper call is blocked."""
    retry_interval = interval_s
    outage_reported = False
    while not stop_event.wait(retry_interval):
        device = device_ref()
        if device is None:
            return
        try:
            device.pybladerf_dispatch_rf_events()
        except BaseException as exc:
            if not outage_reported:
                device._record_rf_event_poller_error(exc)
                outage_reported = True
            retry_interval = min(max(interval_s, retry_interval * 2), 1.0)
            del device
            continue
        retry_interval = interval_s
        outage_reported = False
        del device


def _reject_rf_event_poller_close(poller_thread, current_thread) -> None:
    if poller_thread is current_thread:
        raise RuntimeError(
            'pybladerf_close() cannot run from an RF event callback')


def _reject_rf_event_callback_close(dispatch_thread_id,
                                    current_thread_id: int) -> None:
    if (dispatch_thread_id is not None and
            dispatch_thread_id == current_thread_id):
        raise RuntimeError(
            'pybladerf_close() cannot run from an RF event callback')


def _reject_stream_callback_close(callback_thread_ids,
                                  current_thread_id: int) -> None:
    if current_thread_id in callback_thread_ids:
        raise RuntimeError(
            'pybladerf_close() cannot run from a stream callback')


def _reject_stream_callback_deinit(callback_thread_ids,
                                   current_thread_id: int) -> None:
    if current_thread_id in callback_thread_ids:
        raise RuntimeError(
            'pybladerf_deinit_stream() cannot run from a stream callback')


def _reject_rf_event_callback_deinit(dispatch_thread_id,
                                    current_thread_id: int) -> None:
    if (dispatch_thread_id is not None and
            dispatch_thread_id == current_thread_id):
        raise RuntimeError(
            'pybladerf_deinit_stream() cannot run from an RF event callback')


def _start_rf_event_poller(poller, on_failure) -> None:
    try:
        poller.start()
    except RuntimeError as exc:
        on_failure(exc)
        raise


def _remove_last_rf_event_callback(callbacks, callback) -> bool:
    """Roll back the exact registration whose poller failed to start."""
    for index in range(len(callbacks) - 1, -1, -1):
        if callbacks[index] is callback:
            del callbacks[index]
            return True
    return False


def _require_no_async_streams(stream_count: int,
                              creations_active: int) -> None:
    if stream_count != 0 or creations_active != 0:
        raise RuntimeError(
            'deinitialize all async RX/TX streams before closing the device')


def _begin_rx_data_delivery(lock, dispatch_events, defer_delivery,
                            dispatch_deferred, delivery_revoked,
                            dispatch_withheld) -> bool:
    """Serialize an admitted IQ callback against RF-event delivery.

    The native epoch check and this Python callback are separated by the
    callback boundary. Re-drain events while holding the same lock used by the
    event poller, then keep it held until the caller finishes delivering IQ.
    Thus an invalidation is observed either before this block is delivered or
    after its callback has completed; it cannot be announced first and then
    followed by stale IQ.
    """
    if not lock.acquire(False):
        defer_delivery()
        return False

    try:
        if not dispatch_events():
            defer_delivery()
            lock.release()
            return False
        dispatch_deferred()
        if delivery_revoked():
            dispatch_withheld()
            lock.release()
            return False
        return True
    except BaseException:
        lock.release()
        raise


def _clear_sync_rx_output(samples, num_samples: int) -> None:
    """Clear exactly the interleaved IQ range passed to native sync_rx."""
    # The public validator accepts any C-contiguous shape. Flattening preserves
    # the pointer's C order and avoids treating complex-sample count as a row
    # count for multidimensional or oversized caller arrays.
    samples.reshape(-1)[:2 * num_samples].fill(0)

# `flags` on an `rx_data_withheld` native event is a bitmask. Export the
# timestamp-continuity reason so Python consumers can distinguish it from an
# epoch boundary or missing certificate.
RF_INVALIDATE_FREQUENCY = cbladerf.BLADERF_RF_INVALIDATE_FREQUENCY
RF_INVALIDATE_SAMPLE_RATE = cbladerf.BLADERF_RF_INVALIDATE_SAMPLE_RATE
RF_INVALIDATE_BANDWIDTH = cbladerf.BLADERF_RF_INVALIDATE_BANDWIDTH
RF_REQUIRE_PLL_LOCKED = cbladerf.BLADERF_RF_REQUIRE_PLL_LOCKED
RF_REQUIRE_ENSM_RX = cbladerf.BLADERF_RF_REQUIRE_ENSM_RX
RF_REQUIRE_DATAPATH_ARMED = cbladerf.BLADERF_RF_REQUIRE_DATAPATH_ARMED
RF_REQUIRE_EPOCH_VALID = cbladerf.BLADERF_RF_REQUIRE_EPOCH_VALID
RF_REQUIRE_BBPLL_LOCKED = cbladerf.BLADERF_RF_REQUIRE_BBPLL_LOCKED
RF_REQUIRE_FIRST_HOST_DATA = cbladerf.BLADERF_RF_REQUIRE_FIRST_HOST_DATA
RF_REQUIRE_RX_X2_HOST_DATA = cbladerf.BLADERF_RF_REQUIRE_RX_X2_HOST_DATA
RF_REQUIRE_RX_RFDC_CAL_DONE = cbladerf.BLADERF_RF_REQUIRE_RX_RFDC_CAL_DONE
RF_INVALIDATE_GAIN = cbladerf.BLADERF_RF_INVALIDATE_GAIN
RF_INVALIDATE_GAIN_MODE = cbladerf.BLADERF_RF_INVALIDATE_GAIN_MODE
RF_INVALIDATE_RF_PORT = cbladerf.BLADERF_RF_INVALIDATE_RF_PORT
RF_INVALIDATE_CORRECTION = cbladerf.BLADERF_RF_INVALIDATE_CORRECTION
RF_INVALIDATE_RX_MUX = cbladerf.BLADERF_RF_INVALIDATE_RX_MUX
RF_INVALIDATE_LOOPBACK = cbladerf.BLADERF_RF_INVALIDATE_LOOPBACK
RF_INVALIDATE_MODULE = cbladerf.BLADERF_RF_INVALIDATE_MODULE
RF_INVALIDATE_RFIC_REG = cbladerf.BLADERF_RF_INVALIDATE_RFIC_REG
RF_INVALIDATE_RX_FIR = cbladerf.BLADERF_RF_INVALIDATE_RX_FIR
RF_INVALIDATE_TX_FIR = cbladerf.BLADERF_RF_INVALIDATE_TX_FIR
RF_INVALIDATE_CONFIG_GPIO = cbladerf.BLADERF_RF_INVALIDATE_CONFIG_GPIO
RF_INVALIDATE_WISHBONE = cbladerf.BLADERF_RF_INVALIDATE_WISHBONE
RF_INVALIDATE_TRIGGER = cbladerf.BLADERF_RF_INVALIDATE_TRIGGER
RF_INVALIDATE_FEATURE = cbladerf.BLADERF_RF_INVALIDATE_FEATURE
RF_INVALIDATE_RX_CHANNEL_STATE_CHANGED = (
    cbladerf.BLADERF_RF_INVALIDATE_RX_CHANNEL_STATE_CHANGED)
RF_INVALIDATE_RX_CHANNEL_STATUS_UNAVAILABLE = (
    cbladerf.BLADERF_RF_INVALIDATE_RX_CHANNEL_STATUS_UNAVAILABLE)
RF_INVALIDATE_CLOCK = cbladerf.BLADERF_RF_INVALIDATE_CLOCK
RF_INVALIDATE_STREAM_CONFIG = cbladerf.BLADERF_RF_INVALIDATE_STREAM_CONFIG
RF_WITHHELD_EPOCH_UNCERTIFIED = cbladerf.BLADERF_RF_WITHHELD_EPOCH_UNCERTIFIED
RF_WITHHELD_EPOCH_OR_TIMESTAMP_MISMATCH = (
    cbladerf.BLADERF_RF_WITHHELD_EPOCH_OR_TIMESTAMP_MISMATCH)
RF_WITHHELD_TIMESTAMP_DISCONTINUITY = (
    cbladerf.BLADERF_RF_WITHHELD_TIMESTAMP_DISCONTINUITY)
RF_WITHHELD_SHORT_TRANSFER = cbladerf.BLADERF_RF_WITHHELD_SHORT_TRANSFER
RF_WITHHELD_USB_OVERFLOW = cbladerf.BLADERF_RF_WITHHELD_USB_OVERFLOW
RF_WITHHELD_USB_TRANSFER_ERROR = (
    cbladerf.BLADERF_RF_WITHHELD_USB_TRANSFER_ERROR)
RF_WITHHELD_USB_TIMEOUT = cbladerf.BLADERF_RF_WITHHELD_USB_TIMEOUT
RF_WITHHELD_DEVICE_LOST = cbladerf.BLADERF_RF_WITHHELD_DEVICE_LOST
RF_WITHHELD_SYNC_TIMEOUT = cbladerf.BLADERF_RF_WITHHELD_SYNC_TIMEOUT
RF_WITHHELD_RX_CHANNEL_SELECTION = (
    cbladerf.BLADERF_RF_WITHHELD_RX_CHANNEL_SELECTION)
RF_EVENT_F_FPGA_TIMESTAMP_VALID = (
    cbladerf.BLADERF_RF_EVENT_F_FPGA_TIMESTAMP_VALID)
RF_EVENT_F_RX_CLIPPING_RX1 = cbladerf.BLADERF_RF_EVENT_F_RX_CLIPPING_RX1
RF_EVENT_F_RX_CLIPPING_RX2 = cbladerf.BLADERF_RF_EVENT_F_RX_CLIPPING_RX2
RF_EVENT_F_RX_X2_LAYOUT = cbladerf.BLADERF_RF_EVENT_F_RX_X2_LAYOUT
RF_EVENT_F_TRANSITION_RX2 = cbladerf.BLADERF_RF_EVENT_F_TRANSITION_RX2
RF_EVENT_F_TRANSITION_CHANNEL_VALID = (
    cbladerf.BLADERF_RF_EVENT_F_TRANSITION_CHANNEL_VALID)
RF_EVENT_F_SOURCE_PROVENANCE_UNKNOWN = (
    cbladerf.BLADERF_RF_EVENT_F_SOURCE_PROVENANCE_UNKNOWN)
RF_EVENT_F_NIOS_FAILURE_STAGE_VALID = (
    cbladerf.BLADERF_RF_EVENT_F_NIOS_FAILURE_STAGE_VALID)
RF_NIOS_FAILURE_PLL_LOCK_TIMEOUT = (
    cbladerf.BLADERF_RF_NIOS_FAILURE_PLL_LOCK_TIMEOUT)
RF_EVT_NIOS_RETUNE_RESPONSE = cbladerf.BLADERF_RF_EVT_NIOS_RETUNE_RESPONSE
RF_EVT_RX_RETUNE_FAILED = cbladerf.BLADERF_RF_EVT_RX_RETUNE_FAILED
RF_EVT_TX_RETUNE_FAILED = cbladerf.BLADERF_RF_EVT_TX_RETUNE_FAILED
RF_NIOS_FAILURE_TX_QUAD_CALIBRATION = (
    cbladerf.BLADERF_RF_NIOS_FAILURE_TX_QUAD_CALIBRATION)
RF_NIOS_FAILURE_RFIC_FAULTED = (
    cbladerf.BLADERF_RF_NIOS_FAILURE_RFIC_FAULTED)
RF_NIOS_FAILURE_SCHEDULE = cbladerf.BLADERF_RF_NIOS_FAILURE_SCHEDULE
RF_NIOS_FAILURE_TIMER_STOPPED = (
    cbladerf.BLADERF_RF_NIOS_FAILURE_TIMER_STOPPED)
RF_NIOS_FAILURE_INTERNAL = cbladerf.BLADERF_RF_NIOS_FAILURE_INTERNAL
RF_INVALIDATE_TUNING_MODE = cbladerf.BLADERF_RF_INVALIDATE_TUNING_MODE
RF_INVALIDATE_DEVICE_RESET = cbladerf.BLADERF_RF_INVALIDATE_DEVICE_RESET
RF_INVALIDATE_FPGA_RELOAD = cbladerf.BLADERF_RF_INVALIDATE_FPGA_RELOAD
RF_INVALIDATE_BOOTLOADER = cbladerf.BLADERF_RF_INVALIDATE_BOOTLOADER
RF_INVALIDATE_FPGA_RX_FAULT = cbladerf.BLADERF_RF_INVALIDATE_FPGA_RX_FAULT
RF_FPGA_RX_FAULT_CAUSES_VALID = cbladerf.BLADERF_RF_FPGA_RX_FAULT_CAUSES_VALID
RF_FPGA_RX_FAULT_SPEED_MISMATCH = cbladerf.BLADERF_RF_FPGA_RX_FAULT_SPEED_MISMATCH
RF_FPGA_RX_FAULT_START_NO_PROGRESS = cbladerf.BLADERF_RF_FPGA_RX_FAULT_START_NO_PROGRESS
RF_FPGA_RX_FAULT_GPIF_TIMEOUT = cbladerf.BLADERF_RF_FPGA_RX_FAULT_GPIF_TIMEOUT
RF_FPGA_RX_FAULT_PROTOCOL_ERROR = cbladerf.BLADERF_RF_FPGA_RX_FAULT_PROTOCOL_ERROR
RF_FPGA_RX_FAULT_FIFO_ABORT = cbladerf.BLADERF_RF_FPGA_RX_FAULT_FIFO_ABORT
RF_INVALIDATE_FPGA_STATUS_UNAVAILABLE = (
    cbladerf.BLADERF_RF_INVALIDATE_FPGA_STATUS_UNAVAILABLE)
RF_INVALIDATE_RFIC_PLL_UNLOCKED = cbladerf.BLADERF_RF_INVALIDATE_RFIC_PLL_UNLOCKED
RF_INVALIDATE_RFIC_ENSM_NOT_RX = cbladerf.BLADERF_RF_INVALIDATE_RFIC_ENSM_NOT_RX
RF_INVALIDATE_RFIC_STATUS_UNAVAILABLE = (
    cbladerf.BLADERF_RF_INVALIDATE_RFIC_STATUS_UNAVAILABLE)
RF_INVALIDATE_RFIC_BBPLL_UNLOCKED = (
    cbladerf.BLADERF_RF_INVALIDATE_RFIC_BBPLL_UNLOCKED)
RF_INVALIDATE_FPGA_RX_LOSS_STATUS_UNAVAILABLE = (
    cbladerf.BLADERF_RF_INVALIDATE_FPGA_RX_LOSS_STATUS_UNAVAILABLE)
RF_STREAM_STATUS_OVERRUN = cbladerf.BLADERF_RF_STREAM_STATUS_OVERRUN
RF_STREAM_STATUS_FPGA_RX_LOSS = (
    cbladerf.BLADERF_RF_STREAM_STATUS_FPGA_RX_LOSS)
RF_STREAM_STATUS_SYNC_RX_QUEUE = (
    cbladerf.BLADERF_RF_STREAM_STATUS_SYNC_RX_QUEUE)
RF_STREAM_STATUS_ASYNC_USB = (
    cbladerf.BLADERF_RF_STREAM_STATUS_ASYNC_USB)
RF_STREAM_STATUS_TIMESTAMP_DISCONTINUITY = (
    cbladerf.BLADERF_RF_STREAM_STATUS_TIMESTAMP_DISCONTINUITY)
RF_STREAM_STATUS_RUNTIME_STATE_FAULT = (
    cbladerf.BLADERF_RF_STREAM_STATUS_RUNTIME_STATE_FAULT)
RF_STREAM_STATUS_SYNC_RX_RING_FULL = (
    cbladerf.BLADERF_RF_STREAM_STATUS_SYNC_RX_RING_FULL)
RF_STREAM_STATUS_SYNC_RX_REORDER = (
    cbladerf.BLADERF_RF_STREAM_STATUS_SYNC_RX_REORDER)
RF_STREAM_STATUS_SYNC_RX_SEQUENCE_TRACKER = (
    cbladerf.BLADERF_RF_STREAM_STATUS_SYNC_RX_SEQUENCE_TRACKER)


def _rf_invalidation_reason(event_type: int, flags: int):
    if event_type != cbladerf.BLADERF_RF_EVT_RX_DATA_INVALIDATED:
        return None
    reasons = {
        RF_INVALIDATE_FREQUENCY: 'frequency',
        RF_INVALIDATE_SAMPLE_RATE: 'sample_rate',
        RF_INVALIDATE_BANDWIDTH: 'bandwidth',
        RF_INVALIDATE_GAIN: 'gain',
        RF_INVALIDATE_GAIN_MODE: 'gain_mode',
        RF_INVALIDATE_RF_PORT: 'rf_port',
        RF_INVALIDATE_CORRECTION: 'correction',
        RF_INVALIDATE_RX_MUX: 'rx_mux',
        RF_INVALIDATE_LOOPBACK: 'loopback',
        RF_INVALIDATE_MODULE: 'module',
        RF_INVALIDATE_RFIC_REG: 'rfic_register',
        RF_INVALIDATE_RX_FIR: 'rx_fir',
        RF_INVALIDATE_TX_FIR: 'tx_fir',
        RF_INVALIDATE_CONFIG_GPIO: 'config_gpio',
        RF_INVALIDATE_WISHBONE: 'wishbone',
        RF_INVALIDATE_TRIGGER: 'trigger',
        RF_INVALIDATE_FEATURE: 'feature',
        RF_INVALIDATE_RX_CHANNEL_STATE_CHANGED: 'rx_channel_state_changed',
        RF_INVALIDATE_RX_CHANNEL_STATUS_UNAVAILABLE:
            'rx_channel_status_unavailable',
        RF_INVALIDATE_CLOCK: 'clock',
        RF_INVALIDATE_STREAM_CONFIG: 'stream_config',
        RF_INVALIDATE_TUNING_MODE: 'tuning_mode',
        RF_INVALIDATE_DEVICE_RESET: 'device_reset',
        RF_INVALIDATE_FPGA_RELOAD: 'fpga_reload',
        RF_INVALIDATE_BOOTLOADER: 'bootloader',
        RF_INVALIDATE_FPGA_RX_FAULT: 'fpga_rx_fault',
        RF_INVALIDATE_FPGA_STATUS_UNAVAILABLE: 'fpga_status_unavailable',
        RF_INVALIDATE_RFIC_PLL_UNLOCKED: 'rfic_pll_unlocked',
        RF_INVALIDATE_RFIC_ENSM_NOT_RX: 'rfic_ensm_not_rx',
        RF_INVALIDATE_RFIC_STATUS_UNAVAILABLE: 'rfic_status_unavailable',
        RF_INVALIDATE_RFIC_BBPLL_UNLOCKED: 'rfic_bbpll_unlocked',
        RF_INVALIDATE_FPGA_RX_LOSS_STATUS_UNAVAILABLE:
            'fpga_rx_loss_status_unavailable',
    }
    return reasons.get(flags, 'unknown')


def _rf_event_validity_fields(event_type: int, flags: int,
                              rfic_status: int = 0,
                              epoch_id: int = 0) -> dict:
    timestamp_fields = (
        {'fpga_timestamp_valid': True}
        if flags & cbladerf.BLADERF_RF_EVENT_F_FPGA_TIMESTAMP_VALID
        else {}
    )
    provenance_fields = (
        {'source_provenance': 'unknown', 'provenance_unknown': True}
        if flags & cbladerf.BLADERF_RF_EVENT_F_SOURCE_PROVENANCE_UNKNOWN
        else {})
    invalid_rx_fields = {
        'iq_valid': False,
        'rx_epoch_valid': False,
        'affected_rx_channels': ['RX1', 'RX2'],
    }
    tx_epoch_fields = {'tx_epoch_id': int(epoch_id)}
    if event_type in (cbladerf.BLADERF_RF_EVT_TX_LINK_VALID,
                      cbladerf.BLADERF_RF_EVT_TX_STATUS_RECOVERED):
        return {'tx_link_valid': True,
                **({'tx_rfic_state_valid': False, 'tx_valid': False}
                   if event_type == cbladerf.BLADERF_RF_EVT_TX_LINK_VALID
                   else {}),
                **({'tx_rfic_state_valid': True, 'tx_valid': True}
                   if event_type == cbladerf.BLADERF_RF_EVT_TX_STATUS_RECOVERED
                   else {}),
                'affected_tx_channels': ['TX1', 'TX2'],
                **tx_epoch_fields}
    if event_type == cbladerf.BLADERF_RF_EVT_TX_RFIC_STATE_VALID:
        return {'tx_rfic_state_valid': True,
                'affected_tx_channels': ['TX1', 'TX2'],
                **tx_epoch_fields}
    if event_type in (cbladerf.BLADERF_RF_EVT_TX_UNDERRUN,
                      cbladerf.BLADERF_RF_EVT_TX_COUNTER_RESET):
        return {'tx_link_valid': False,
                'tx_valid': False,
                'affected_tx_channels': ['TX1', 'TX2'],
                **tx_epoch_fields,
                'tx_loss_event_count': ((<uint64_t>rfic_status) << 32) |
                                       <uint32_t>flags}
    if event_type in (cbladerf.BLADERF_RF_EVT_TX_RFIC_STATE_INVALID,
                      cbladerf.BLADERF_RF_EVT_TX_CONFIGURATION_INVALID):
        return {'tx_rfic_state_valid': False,
                'tx_valid': False,
                'tx_frequency_valid': False,
                'affected_tx_channels': ['TX1', 'TX2'],
                **tx_epoch_fields}
    if event_type == cbladerf.BLADERF_RF_EVT_TX_RETUNE_FAILED:
        return {'tx_valid': False,
                'tx_rfic_state_valid': False,
                'tx_frequency_valid': False,
                'affected_tx_channels': ['TX1', 'TX2'],
                **({'tx_retune_failure_count': int(flags)}
                   if not (flags &
                           cbladerf.BLADERF_RF_EVENT_F_NIOS_FAILURE_STAGE_VALID)
                   else {}),
                **tx_epoch_fields}
    if event_type == cbladerf.BLADERF_RF_EVT_RX_RETUNE_FAILED:
        # Queue acceptance already revoked RX validity. This deferred failure
        # is diagnostic evidence about that queued request; it must not revoke
        # a later epoch that has since been explicitly certified.
        return {'rx_retune_failure_count': int(flags)}
    if event_type == cbladerf.BLADERF_RF_EVT_RX_RETUNE_STATUS_UNAVAILABLE:
        # Failure-counter observability is diagnostic. The queued operation
        # had already invalidated RX on acceptance, and the native event does
        # not alter a subsequently certified epoch.
        return {'rx_retune_status_available': False}
    if event_type == cbladerf.BLADERF_RF_EVT_TX_RETUNE_PENDING:
        return {'tx_valid': False,
                'tx_rfic_state_valid': False,
                'tx_frequency_valid': False,
                'affected_tx_channels': ['TX1', 'TX2'],
                **tx_epoch_fields}
    if event_type == cbladerf.BLADERF_RF_EVT_TX_RETUNE_APPLIED:
        return {'tx_valid': False,
                'tx_rfic_state_valid': False,
                'tx_frequency_valid': False,
                'affected_tx_channels': ['TX1', 'TX2'],
                **tx_epoch_fields}
    if event_type == cbladerf.BLADERF_RF_EVT_TX_RETUNE_COMPLETION_LOST:
        return {'tx_valid': False,
                'tx_rfic_state_valid': False,
                'tx_frequency_valid': False,
                'affected_tx_channels': ['TX1', 'TX2'],
                **tx_epoch_fields}
    if event_type == cbladerf.BLADERF_RF_EVT_TX_RETUNE_VALID:
        return {'tx_frequency_valid': True,
                'affected_tx_channels': ['TX1', 'TX2'],
                **tx_epoch_fields}
    if event_type == cbladerf.BLADERF_RF_EVT_TX_FREQUENCY_INVALID:
        return {'tx_valid': False,
                'tx_rfic_state_valid': False,
                'tx_frequency_valid': False,
                'affected_tx_channels': ['TX1', 'TX2'],
                **tx_epoch_fields}
    if event_type in (
            cbladerf.BLADERF_RF_EVT_TX_LINK_FAULT,
            cbladerf.BLADERF_RF_EVT_TX_TRANSPORT_ERROR):
        return {'tx_link_valid': False,
                'tx_valid': False,
                'affected_tx_channels': ['TX1', 'TX2'],
                **tx_epoch_fields}
    if event_type in (cbladerf.BLADERF_RF_EVT_TX_STATUS_UNAVAILABLE,
                      cbladerf.BLADERF_RF_EVT_TX_STREAM_STOPPED,
                      cbladerf.BLADERF_RF_EVT_TX_EPOCH_INVALID):
        return {'tx_link_valid': False,
                'tx_rfic_state_valid': False,
                'tx_valid': False,
                **({'tx_frequency_valid': False}
                   if event_type ==
                       cbladerf.BLADERF_RF_EVT_TX_STATUS_UNAVAILABLE
                   else {}),
                'affected_tx_channels': ['TX1', 'TX2'],
                **tx_epoch_fields}
    channel_fields = (
        {'transition_channel': 'RX2'
         if flags & cbladerf.BLADERF_RF_EVENT_F_TRANSITION_RX2 else 'RX1'}
        if flags & cbladerf.BLADERF_RF_EVENT_F_TRANSITION_CHANNEL_VALID
        else {})
    if event_type in (
            cbladerf.BLADERF_RF_EVT_RX_FIRST_VALID_HOST_DATA,
            cbladerf.BLADERF_RF_EVT_RX_DATA_RESUMED):
        layout_fields = (
            {'rx_layout': 'RX_X2'}
            if flags & cbladerf.BLADERF_RF_EVENT_F_RX_X2_LAYOUT
            else {'rx_layout': 'RX_X1'})
        if flags & PYBLADERF_META_STATUS_OVERRUN:
            # These lifecycle events carry bladerf_metadata.status in flags.
            # A block marked overrun is not a complete valid-IQ boundary even
            # if its epoch tag and timestamp passed the structural checks.
            return {**timestamp_fields, **layout_fields, **channel_fields,
                    **invalid_rx_fields,
                    'overrun_source': 'metadata_status'}
        # Native host-data lifecycle events are created from the stored
        # RX_EPOCH_VALID certificate and carry its transaction/epoch IDs.
        # The first host-validated META packet therefore confirms both the
        # epoch and the IQ admission contract, even though this event is not
        # itself typed RX_EPOCH_VALID.
        return {**timestamp_fields, **layout_fields, **channel_fields,
                'iq_valid': True, 'rx_epoch_valid': True}
    if event_type == cbladerf.BLADERF_RF_EVT_RX_DATA_INVALIDATED:
        # The native RX epoch is shared by RX1 and RX2. Invalidating its
        # certificate revokes both lanes, including when the configuration
        # operation was initiated through only one channel handle.
        result = {**timestamp_fields, **invalid_rx_fields,
                  'rx_epoch_valid': False}
        if (flags != cbladerf.BLADERF_RF_INVALIDATE_FPGA_RX_FAULT or
                not (rfic_status &
                     cbladerf.BLADERF_RF_FPGA_RX_FAULT_CAUSES_VALID)):
            return result
        cause_bits = (
            (cbladerf.BLADERF_RF_FPGA_RX_FAULT_SPEED_MISMATCH,
             'speed_mismatch'),
            (cbladerf.BLADERF_RF_FPGA_RX_FAULT_START_NO_PROGRESS,
             'start_no_progress'),
            (cbladerf.BLADERF_RF_FPGA_RX_FAULT_GPIF_TIMEOUT,
             'gpif_timeout'),
            (cbladerf.BLADERF_RF_FPGA_RX_FAULT_PROTOCOL_ERROR,
             'protocol_error'),
            (cbladerf.BLADERF_RF_FPGA_RX_FAULT_FIFO_ABORT,
             'fifo_abort'),
        )
        causes = [name for bit, name in cause_bits if rfic_status & bit]
        result['fpga_rx_fault_causes'] = causes
        return result
    if event_type == cbladerf.BLADERF_RF_EVT_RX_EPOCH_VALID:
        # FPGA admission has opened, but no host META packet has yet crossed
        # the epoch/timestamp validator.
        return {**timestamp_fields, **channel_fields, **invalid_rx_fields,
                'rx_epoch_valid': True}
    if event_type == cbladerf.BLADERF_RF_EVT_RX_CAPTURE_CLOSED:
        return {**channel_fields, **invalid_rx_fields,
                'rx_epoch_valid': False,
                'rx_capture_closed': True}
    if event_type == cbladerf.BLADERF_RF_EVT_RX_ADC_CLIPPING:
        clipped = []
        if flags & RF_EVENT_F_RX_CLIPPING_RX1:
            clipped.append('RX1')
        if flags & RF_EVENT_F_RX_CLIPPING_RX2:
            clipped.append('RX2')
        return {**timestamp_fields, 'adc_clipped_channels': clipped,
                'iq_quality_degraded': True, 'iq_valid': True,
                'rx_epoch_valid': True}
    if event_type == cbladerf.BLADERF_RF_EVT_RX_INVALIDATION_CHANNEL:
        return {**channel_fields, **invalid_rx_fields,
                'invalidation_context': True}
    if event_type == cbladerf.BLADERF_RF_EVT_RX_STREAM_OVERRUN:
        source_flags = (
            (RF_STREAM_STATUS_FPGA_RX_LOSS, 'fpga_rx_loss_counter'),
            (RF_STREAM_STATUS_SYNC_RX_QUEUE, 'sync_rx_queue'),
            (RF_STREAM_STATUS_ASYNC_USB, 'async_usb_transport'),
            (RF_STREAM_STATUS_TIMESTAMP_DISCONTINUITY,
             'timestamp_discontinuity'),
            (RF_STREAM_STATUS_RUNTIME_STATE_FAULT, 'runtime_state_fault'),
        )
        sources = [name for bit, name in source_flags if flags & bit]
        if not sources:
            sources = ['host_stream_integrity']
        detail_flags = (
            (RF_STREAM_STATUS_SYNC_RX_RING_FULL, 'sync_rx_ring_full'),
            (RF_STREAM_STATUS_SYNC_RX_REORDER, 'sync_rx_reorder_window'),
            (RF_STREAM_STATUS_SYNC_RX_SEQUENCE_TRACKER,
             'sync_rx_sequence_tracker_full'),
        )
        details = [name for bit, name in detail_flags if flags & bit]
        result = {**timestamp_fields, **channel_fields, **invalid_rx_fields,
                  **provenance_fields,
                  'overrun_source': sources[0] if len(sources) == 1 else sources}
        if details:
            result['overrun_detail'] = (
                details[0] if len(details) == 1 else details)
        return result
    if event_type in (
            cbladerf.BLADERF_RF_EVT_CONFIG_ACCEPTED,
            cbladerf.BLADERF_RF_EVT_SPI_DONE,
            cbladerf.BLADERF_RF_EVT_RX_PLL_LOCKED,
            cbladerf.BLADERF_RF_EVT_ENSM_RX,
            cbladerf.BLADERF_RF_EVT_RX_BBDC_CAL_DONE,
            cbladerf.BLADERF_RF_EVT_RX_RFDC_CAL_DONE,
            cbladerf.BLADERF_RF_EVT_RX_QUAD_CAL_DONE,
            cbladerf.BLADERF_RF_EVT_RX_EPOCH_INVALID,
            cbladerf.BLADERF_RF_EVT_ERROR,
            cbladerf.BLADERF_RF_EVT_LO_SET_RETURNED,
            cbladerf.BLADERF_RF_EVT_LO_READBACK_MATCH,
            cbladerf.BLADERF_RF_EVT_SPI_WRITE_BEGIN,
            cbladerf.BLADERF_RF_EVT_NIOS_RETUNE_BEGIN,
            cbladerf.BLADERF_RF_EVT_NIOS_RETUNE_USB_OUT_DONE,
            cbladerf.BLADERF_RF_EVT_NIOS_RETUNE_RESPONSE,
            cbladerf.BLADERF_RF_EVT_RX_DATAPATH_ARMED,
            cbladerf.BLADERF_RF_EVT_CONTROL_PLANE_CONFIRMED,
            cbladerf.BLADERF_RF_EVT_RX_FORMAT_UNSUPPORTED,
            cbladerf.BLADERF_RF_EVT_RX_EPOCH_ABORT_FAILED,
            cbladerf.BLADERF_RF_EVT_RX_BBPLL_LOCKED,
            cbladerf.BLADERF_RF_EVT_RX_LAYOUT_UNSUPPORTED):
        return {**timestamp_fields, **channel_fields, **invalid_rx_fields,
                **({'rx_epoch_valid': False}
                   if event_type in (
                       cbladerf.BLADERF_RF_EVT_RX_EPOCH_INVALID,
                       cbladerf.BLADERF_RF_EVT_RX_EPOCH_ABORT_FAILED)
                   else {})}
    if event_type == cbladerf.BLADERF_RF_EVT_RX_SWEEP_BEGIN:
        # The RX epoch stays open and keeps admitting samples, so do not
        # close the delivery fence (iq_valid False would, until a host-data
        # event that a session never produces). Their LO is certified only
        # by sweep records from here on.
        return {**timestamp_fields, 'rx_sweep_active': True,
                'rx_epoch_open': True,
                'rx_lo_certified_by': 'sweep_records'}
    if event_type == cbladerf.BLADERF_RF_EVT_RX_SWEEP_END:
        # RX_DATA_INVALIDATED follows; a new transition certifies again.
        return {**timestamp_fields, **invalid_rx_fields,
                'rx_sweep_active': False}
    if event_type != cbladerf.BLADERF_RF_EVT_RX_DATA_WITHHELD:
        # RF event enums can grow independently of this wrapper. An unknown
        # event may describe either direction. An older consumer cannot
        # safely keep either direction valid when it cannot classify it.
        return {**timestamp_fields, **channel_fields, **invalid_rx_fields,
                'rx_epoch_valid': False,
                'tx_link_valid': False,
                'tx_valid': False,
                'tx_rfic_state_valid': False,
                'tx_frequency_valid': False,
                'affected_tx_channels': ['TX1', 'TX2'],
                'event_type_unknown': True}
    reasons = {
        RF_WITHHELD_EPOCH_UNCERTIFIED: 'epoch_uncertified',
        RF_WITHHELD_EPOCH_OR_TIMESTAMP_MISMATCH: 'epoch_or_timestamp_mismatch',
        RF_WITHHELD_TIMESTAMP_DISCONTINUITY: 'timestamp_discontinuity',
        RF_WITHHELD_SHORT_TRANSFER: 'short_transfer',
        RF_WITHHELD_USB_OVERFLOW: 'usb_overflow',
        RF_WITHHELD_USB_TRANSFER_ERROR: 'usb_transfer_error',
        RF_WITHHELD_USB_TIMEOUT: 'usb_timeout',
        RF_WITHHELD_DEVICE_LOST: 'device_lost',
        RF_WITHHELD_SYNC_TIMEOUT: 'sync_timeout',
        RF_WITHHELD_RX_CHANNEL_SELECTION: 'rx_channel_selection',
    }
    reason = flags & ~(RF_EVENT_F_FPGA_TIMESTAMP_VALID |
                       cbladerf.BLADERF_RF_EVENT_F_SOURCE_PROVENANCE_UNKNOWN |
                       cbladerf.BLADERF_RF_EVENT_F_RX_X2_LAYOUT |
                       cbladerf.BLADERF_RF_EVENT_F_TRANSITION_RX2 |
                       cbladerf.BLADERF_RF_EVENT_F_TRANSITION_CHANNEL_VALID)
    return {**timestamp_fields, **channel_fields, **invalid_rx_fields,
            **provenance_fields,
            'withheld_reason': reasons.get(reason, 'unknown')}


def _rf_event_frequency_fields(event_type: int,
                               requested_frequency_hz: int,
                               readback_frequency_hz: int) -> dict:
    tx_request_events = (
        cbladerf.BLADERF_RF_EVT_TX_RETUNE_PENDING,
        cbladerf.BLADERF_RF_EVT_TX_RETUNE_APPLIED,
        cbladerf.BLADERF_RF_EVT_TX_RETUNE_COMPLETION_LOST,
        cbladerf.BLADERF_RF_EVT_TX_RETUNE_VALID,
        cbladerf.BLADERF_RF_EVT_TX_FREQUENCY_INVALID,
        cbladerf.BLADERF_RF_EVT_TX_RETUNE_FAILED,
    )
    tx_readback_events = (
        cbladerf.BLADERF_RF_EVT_TX_RETUNE_APPLIED,
        cbladerf.BLADERF_RF_EVT_TX_RETUNE_COMPLETION_LOST,
        cbladerf.BLADERF_RF_EVT_TX_RETUNE_VALID,
    )
    return {
        'requested_tx_lo_hz': (requested_frequency_hz
                               if event_type in tx_request_events else None),
        'readback_tx_lo_hz': (readback_frequency_hz
                              if event_type in tx_readback_events and
                              readback_frequency_hz != 0 else None),
    }

def _mark_rf_event_validity_untrusted(events: list) -> list:
    """A retained positive event cannot restore validity without full context.

    The ring reports only retained records, not their per-record sequence
    numbers. Any one of them may precede an overwritten invalidation, so a
    callback cannot safely use it to restore RX IQ or TX link validity.
    """
    for event in events:
        event['history_complete'] = False
        event['validity_untrusted'] = True
        if event.get('iq_valid') is True:
            event['iq_valid'] = False
        if event.get('rx_epoch_valid') is True:
            event['rx_epoch_valid'] = False
        if event.get('tx_link_valid') is True:
            event['tx_link_valid'] = False
        if event.get('tx_valid') is True:
            event['tx_valid'] = False
        if event.get('tx_rfic_state_valid') is True:
            event['tx_rfic_state_valid'] = False
        if event.get('tx_frequency_valid') is True:
            event['tx_frequency_valid'] = False
    return events


def _rf_event_notifications(events, history_complete: bool,
                            after_sequence: int, observed_sequence: int,
                            incomplete_reason: str = 'overrun') -> list:
    """Notify consumers whenever an event batch cannot establish validity.

    A ring overrun, invalid cursor, or a page larger than the caller's buffer
    all require fail-closed validity handling, but only the first loses events.
    """
    notifications = []
    if not history_complete:
        _mark_rf_event_validity_untrusted(events)
        notifications.append({
            'host_monotonic_ns': None,
            'fpga_timestamp': None,
            'transaction_id': 0,
            'epoch_id': 0,
            'requested_rx_lo_hz': None,
            'readback_rx_lo_hz': None,
            'rfic_status': 0,
            'fpga_state': None,
            'event_type': None,
            'event_name': 'rf_event_history_incomplete',
            'flags': 0,
            'error_code': None,
            # A missing event may have revoked the last certificate. The
            # wrapper cannot infer validity from an incomplete history.
            'iq_valid': False,
            'rx_epoch_valid': False,
            'affected_rx_channels': ['RX1', 'RX2'],
            'tx_link_valid': False,
            'tx_valid': False,
            'tx_rfic_state_valid': False,
            'tx_frequency_valid': False,
            'affected_tx_channels': ['TX1', 'TX2'],
            'history_complete': False,
            'incomplete_reason': incomplete_reason,
            'after_sequence': int(after_sequence),
            'observed_through_sequence': int(observed_sequence),
        })
    notifications.extend(events)
    return notifications


def _correlate_rx_invalidation_channel(events: list) -> list:
    """Attach an adjacent channel-context event to its invalidation record.

    C appends the reason event and this companion under one event-ring lock.
    If a cursor starts between them, the context event still carries its own
    epoch and channel; no inference is made for the missing reason.
    """
    for previous, current in zip(events, events[1:]):
        if (previous['event_name'] == 'rx_data_invalidated' and
                current['event_name'] == 'rx_invalidation_channel' and
                previous['epoch_id'] == current['epoch_id'] and
                previous['host_monotonic_ns'] == current['host_monotonic_ns'] and
                'transition_channel' in current):
            previous['transition_channel'] = current['transition_channel']
    return events


class _RFEventCallbackErrors(list):
    """Error history with a clear-independent generation for dispatch."""

    def __init__(self):
        super().__init__()
        self.generation = 0

    def append(self, error) -> None:
        super().append(error)
        self.generation += 1


def _deliver_rf_event(callbacks, callback_errors, event) -> None:
    for callback in list(callbacks):
        try:
            # Subscribers are observers, not owners of the dispatch record.
            # A callback must not be able to rewrite the event that the
            # wrapper itself evaluates for RX/TX validity or that later
            # subscribers receive.
            callback(deepcopy(event))
        except BaseException as exc:
            callback_errors.append({'event': event, 'error': repr(exc)})


def _dispatch_rf_event_batch(callbacks, callback_errors, result,
                             previous_cursor: int) -> list:
    incomplete_reason = result.get('incomplete_reason') or 'overrun'
    if not result['history_complete']:
        callback_errors.append(
            {'error': 'RF event history incomplete',
             'history_complete': False,
             'incomplete_reason': incomplete_reason})
    notifications = _rf_event_notifications(
        result['events'], result['history_complete'], previous_cursor,
        result['next_sequence'],
        incomplete_reason)
    for event in notifications:
        _deliver_rf_event(callbacks, callback_errors, event)
    return notifications


_RX_IQ_REVOKING_EVENTS = {
    'config_accepted', 'rx_data_invalidated', 'rx_epoch_invalid', 'error',
    'rx_stream_overrun', 'rx_data_withheld', 'rx_format_unsupported',
    'rx_layout_unsupported', 'rx_epoch_abort_failed', 'rx_capture_closed',
    'rf_event_history_incomplete', 'rf_event_history_lost',
    'rf_event_poller_error',
}


def _rx_revocation_reason(event: dict):
    """Why this event closes the Python RX delivery fence, or None."""
    if event.get('stale_epoch'):
        return None
    name = str(event.get('event_name', ''))
    if name in _RX_IQ_REVOKING_EVENTS:
        return name
    for key in ('event_type_unknown', 'validity_untrusted'):
        if event.get(key):
            return f'{name}:{key}'
    for key in ('iq_valid', 'rx_epoch_valid'):
        if event.get(key) is False:
            return f'{name}:{key}=False'
    return None


def _last_rx_revocation_reason(events: list):
    reason = None
    for event in events:
        reason = _rx_revocation_reason(event) or reason
    return reason


def _rx_delivery_revoked_after_events(revoked: bool, events: list) -> bool:
    """Apply ordered event evidence to the Python RX delivery fence."""
    for event in events:
        if event.get('stale_epoch'):
            continue
        name = str(event.get('event_name', ''))
        if _rx_revocation_reason(event) is not None:
            revoked = True
        elif name in ('rx_first_valid_host_data', 'rx_data_resumed'):
            if (event.get('iq_valid') is True and
                    event.get('history_complete', True)):
                revoked = False
            else:
                revoked = True
    return revoked


_RX_EPOCH_SCOPED_EVENTS = {
    'rx_data_invalidated', 'rx_epoch_invalid', 'rx_stream_overrun',
    'rx_data_withheld', 'rx_format_unsupported', 'rx_layout_unsupported',
    'rx_epoch_abort_failed', 'rx_capture_closed',
    'rx_first_valid_host_data', 'rx_data_resumed',
    'rx_adc_clipping', 'rx_invalidation_channel',
}


def _annotate_stale_rx_events(events: list, active_epoch,
                              history_complete: bool = True):
    """Keep delayed diagnostics from an older RX transaction out of the
    current epoch's admission state while still delivering them to observers.

    The active identity is (transaction_id, epoch_id, first_valid_timestamp).
    Transaction identity disambiguates the FPGA's 8-bit epoch counter after
    wrap. The timestamp also fences packets tagged with the current epoch ID
    that still precede its FPGA validity boundary.
    """
    if not history_complete:
        return None

    for event in events:
        name = str(event.get('event_name', ''))
        if (event.get('validity_untrusted') or
                event.get('history_complete') is False):
            active_epoch = None
            continue
        if event.get('provenance_unknown'):
            # Preserve the unconditional fail-closed notification without
            # inventing an RX epoch association for an incomplete transfer.
            continue
        event_tx = int(event.get('transaction_id', 0) or 0)
        event_epoch = int(event.get('epoch_id', 0) or 0)
        stale = False

        if (name in _RX_EPOCH_SCOPED_EVENTS and active_epoch is not None):
            active_tx, active_id = active_epoch[:2]
            active_timestamp = (active_epoch[2]
                                if len(active_epoch) > 2 else None)
            if (event_tx != 0 and active_tx != 0 and
                    event_tx != active_tx):
                stale = True
            elif event_epoch != active_id:
                stale = True
            elif (active_timestamp is not None and
                  event.get('fpga_timestamp_valid') and
                  ((int(event.get('fpga_timestamp', 0)) -
                    int(active_timestamp)) & ((1 << 64) - 1)) >=
                      (1 << 63)):
                stale = True
        if stale:
            event['stale_epoch'] = True
            continue

        if name == 'config_accepted':
            active_epoch = None
        elif name == 'rx_epoch_valid':
            active_epoch = (
                event_tx, event_epoch,
                int(event['fpga_timestamp'])
                if event.get('fpga_timestamp_valid') else None)
        elif name in ('rx_first_valid_host_data', 'rx_data_resumed'):
            prior_timestamp = None
            if (active_epoch is not None and
                    active_epoch[:2] == (event_tx, event_epoch) and
                    len(active_epoch) > 2):
                prior_timestamp = active_epoch[2]
            active_epoch = (
                event_tx, event_epoch,
                prior_timestamp if prior_timestamp is not None else
                (int(event['fpga_timestamp'])
                 if event.get('fpga_timestamp_valid') else None))
        elif name in ('rf_event_history_incomplete',
                      'rf_event_poller_error', 'error'):
            active_epoch = None
        elif event.get('event_type_unknown'):
            active_epoch = None
        elif name == 'rx_capture_closed':
            active_epoch = None
    return active_epoch


def _make_rf_event_poller_failure(revoked: bool, exc, callback_errors):
    """Publish a poll failure and revoke wrapper RX admission immediately."""
    notification = {
        'host_monotonic_ns': None,
        'fpga_timestamp': None,
        'transaction_id': 0,
        'epoch_id': 0,
        'requested_rx_lo_hz': None,
        'readback_rx_lo_hz': None,
        'rfic_status': 0,
        'fpga_state': None,
        'event_type': None,
        'event_name': 'rf_event_poller_error',
        'flags': 0,
        'error_code': None,
        'iq_valid': False,
        'rx_epoch_valid': False,
        'affected_rx_channels': ['RX1', 'RX2'],
        'tx_link_valid': False,
        'tx_valid': False,
        'tx_rfic_state_valid': False,
        'tx_frequency_valid': False,
        'affected_tx_channels': ['TX1', 'TX2'],
        'history_complete': False,
        'detail': repr(exc),
    }
    callback_errors.append({
        'error': 'RF event poller failed', 'detail': repr(exc)})
    revoked = _rx_delivery_revoked_after_events(revoked, [notification])
    return revoked, notification


def _rf_event_registration_cursor(cursor: int, tail_result: dict) -> int:
    """Skip replay only when registration observed a complete native tail.

    If the bounded ring already lost events, keep the stale cursor so the
    first poll emits the required fail-closed history-loss notification.
    """
    return (tail_result['next_sequence'] if tail_result['history_complete']
            else cursor)


def _rf_event_dispatch_request(dispatching: bool) -> tuple[bool, bool]:
    """Return (may_dispatch, pending) for a recursive event-drain request.

    ``dispatching`` must mean "the calling thread is the active dispatcher"
    (a callback re-entering the wrapper). A dispatch running on another
    thread is not recursion: treating it as such made the caller report a
    pending batch and also flagged the other thread's batch as pending.
    """
    return (False, True) if dispatching else (True, False)


def _acquire_rf_event_dispatch(lock, wait: bool) -> bool:
    """Take the dispatch lock; with ``wait`` block behind a concurrent batch.

    A waiting caller must not hold any lock that an RF event callback takes;
    otherwise the dispatcher's callback and this caller wait on each other.
    """
    return lock.acquire(True) if wait else lock.acquire(False)


def _rf_event_completion_failed(error_generation_before: int,
                               error_generation_after: int) -> bool:
    """A busy concurrent dispatcher is pending, not a failed API result."""
    return error_generation_after != error_generation_before


def _rx_data_withheld_notification() -> dict:
    """Describe an async RX callback where libbladeRF withheld all IQ."""
    return {
        'host_monotonic_ns': None,
        'fpga_timestamp': None,
        'transaction_id': 0,
        'epoch_id': 0,
        'requested_rx_lo_hz': None,
        'readback_rx_lo_hz': None,
        'rfic_status': 0,
        'fpga_state': None,
        'event_type': None,
        'event_name': 'rx_data_withheld',
        'flags': 0,
        'error_code': None,
        'iq_valid': False,
        'affected_rx_channels': ['RX1', 'RX2'],
    }


def _dispatch_rx_data_withheld(callbacks, callback_errors,
                               already_withheld: bool) -> bool:
    if not callbacks or already_withheld:
        return already_withheld
    _deliver_rf_event(callbacks, callback_errors,
                      _rx_data_withheld_notification())
    return True


def _rf_event_name(event_type: int) -> str:
    if event_type == cbladerf.BLADERF_RF_EVT_CONFIG_ACCEPTED:
        return 'config_accepted'
    if event_type == cbladerf.BLADERF_RF_EVT_SPI_DONE:
        return 'spi_done'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_PLL_LOCKED:
        return 'rx_pll_locked'
    if event_type == cbladerf.BLADERF_RF_EVT_ENSM_RX:
        return 'ensm_rx'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_BBDC_CAL_DONE:
        return 'rx_bbdc_cal_done'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_RFDC_CAL_DONE:
        return 'rx_rfdc_cal_done'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_QUAD_CAL_DONE:
        return 'rx_quad_cal_done'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_DATAPATH_ARMED:
        return 'rx_datapath_armed'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_EPOCH_INVALID:
        return 'rx_epoch_invalid'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_EPOCH_VALID:
        return 'rx_epoch_valid'
    if event_type == cbladerf.BLADERF_RF_EVT_ERROR:
        return 'error'
    if event_type == cbladerf.BLADERF_RF_EVT_LO_SET_RETURNED:
        return 'lo_set_returned'
    if event_type == cbladerf.BLADERF_RF_EVT_LO_READBACK_MATCH:
        return 'lo_readback_match'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_FIRST_VALID_HOST_DATA:
        return 'rx_first_valid_host_data'
    if event_type == cbladerf.BLADERF_RF_EVT_SPI_WRITE_BEGIN:
        return 'spi_write_begin'
    if event_type == cbladerf.BLADERF_RF_EVT_CONTROL_PLANE_CONFIRMED:
        return 'control_plane_confirmed'
    if event_type == cbladerf.BLADERF_RF_EVT_NIOS_RETUNE_BEGIN:
        return 'nios_retune_begin'
    if event_type == cbladerf.BLADERF_RF_EVT_NIOS_RETUNE_USB_OUT_DONE:
        return 'nios_retune_usb_out_done'
    if event_type == cbladerf.BLADERF_RF_EVT_NIOS_RETUNE_RESPONSE:
        return 'nios_retune_response'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_DATA_INVALIDATED:
        return 'rx_data_invalidated'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_STREAM_OVERRUN:
        return 'rx_stream_overrun'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_FORMAT_UNSUPPORTED:
        return 'rx_format_unsupported'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_DATA_RESUMED:
        return 'rx_data_resumed'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_BBPLL_LOCKED:
        return 'rx_bbpll_locked'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_LAYOUT_UNSUPPORTED:
        return 'rx_layout_unsupported'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_INVALIDATION_CHANNEL:
        return 'rx_invalidation_channel'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_CAPTURE_CLOSED:
        return 'rx_capture_closed'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_ADC_CLIPPING:
        return 'rx_adc_clipping'
    if event_type == cbladerf.BLADERF_RF_EVT_TX_LINK_VALID:
        return 'tx_link_valid'
    if event_type == cbladerf.BLADERF_RF_EVT_TX_UNDERRUN:
        return 'tx_underrun'
    if event_type == cbladerf.BLADERF_RF_EVT_TX_LINK_FAULT:
        return 'tx_link_fault'
    if event_type == cbladerf.BLADERF_RF_EVT_TX_STATUS_UNAVAILABLE:
        return 'tx_status_unavailable'
    if event_type == cbladerf.BLADERF_RF_EVT_TX_STREAM_STOPPED:
        return 'tx_stream_stopped'
    if event_type == cbladerf.BLADERF_RF_EVT_TX_COUNTER_RESET:
        return 'tx_counter_reset'
    if event_type == cbladerf.BLADERF_RF_EVT_TX_STATUS_RECOVERED:
        return 'tx_status_recovered'
    if event_type == cbladerf.BLADERF_RF_EVT_TX_EPOCH_INVALID:
        return 'tx_epoch_invalid'
    if event_type == cbladerf.BLADERF_RF_EVT_TX_TRANSPORT_ERROR:
        return 'tx_transport_error'
    if event_type == cbladerf.BLADERF_RF_EVT_TX_RFIC_STATE_VALID:
        return 'tx_rfic_state_valid'
    if event_type == cbladerf.BLADERF_RF_EVT_TX_RFIC_STATE_INVALID:
        return 'tx_rfic_state_invalid'
    if event_type == cbladerf.BLADERF_RF_EVT_TX_RETUNE_FAILED:
        return 'tx_retune_failed'
    if event_type == cbladerf.BLADERF_RF_EVT_TX_RETUNE_PENDING:
        return 'tx_retune_pending'
    if event_type == cbladerf.BLADERF_RF_EVT_TX_RETUNE_APPLIED:
        return 'tx_retune_applied'
    if event_type == cbladerf.BLADERF_RF_EVT_TX_RETUNE_COMPLETION_LOST:
        return 'tx_retune_completion_lost'
    if event_type == cbladerf.BLADERF_RF_EVT_TX_RETUNE_VALID:
        return 'tx_retune_valid'
    if event_type == cbladerf.BLADERF_RF_EVT_TX_FREQUENCY_INVALID:
        return 'tx_frequency_invalid'
    if event_type == cbladerf.BLADERF_RF_EVT_TX_CONFIGURATION_INVALID:
        return 'tx_configuration_invalid'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_RETUNE_FAILED:
        return 'rx_retune_failed'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_RETUNE_STATUS_UNAVAILABLE:
        return 'rx_retune_status_unavailable'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_SWEEP_BEGIN:
        return 'rx_sweep_begin'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_SWEEP_END:
        return 'rx_sweep_end'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_DATA_WITHHELD:
        return 'rx_data_withheld'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_EPOCH_ABORT_FAILED:
        return 'rx_epoch_abort_failed'
    if event_type == cbladerf.BLADERF_RF_EVT_RX_CAPTURE_CLOSED:
        return 'rx_capture_closed'
    return 'rf_transition'


def _rf_event_nios_failure_stage(event_type: int, flags: int,
                                rfic_status: int):
    if (event_type not in (cbladerf.BLADERF_RF_EVT_NIOS_RETUNE_RESPONSE,
                           cbladerf.BLADERF_RF_EVT_RX_RETUNE_FAILED,
                           cbladerf.BLADERF_RF_EVT_TX_RETUNE_FAILED)
            or not (flags &
                    cbladerf.BLADERF_RF_EVENT_F_NIOS_FAILURE_STAGE_VALID)):
        return None
    names = {
        cbladerf.BLADERF_RF_NIOS_FAILURE_INVALID_REQUEST: 'invalid_request',
        cbladerf.BLADERF_RF_NIOS_FAILURE_TIMER_READ: 'timer_read',
        cbladerf.BLADERF_RF_NIOS_FAILURE_QUEUE_FULL: 'queue_full',
        cbladerf.BLADERF_RF_NIOS_FAILURE_INVALID_TIMESTAMP: 'invalid_timestamp',
        cbladerf.BLADERF_RF_NIOS_FAILURE_PROFILE_SLOT_BUSY: 'profile_slot_busy',
        cbladerf.BLADERF_RF_NIOS_FAILURE_PROFILE_LOAD: 'profile_load',
        cbladerf.BLADERF_RF_NIOS_FAILURE_PEER_FREQUENCY_UNKNOWN: 'peer_frequency_unknown',
        cbladerf.BLADERF_RF_NIOS_FAILURE_FASTLOCK_SETUP_WRITE: 'fastlock_setup_write',
        cbladerf.BLADERF_RF_NIOS_FAILURE_PLL_STATUS_READ: 'pll_status_read',
        cbladerf.BLADERF_RF_NIOS_FAILURE_PLL_LOCK_TIMEOUT: 'pll_lock_timeout',
        cbladerf.BLADERF_RF_NIOS_FAILURE_RF_PORT_SELECT: 'rf_port_select',
        cbladerf.BLADERF_RF_NIOS_FAILURE_SPDT_SELECT: 'spdt_select',
        cbladerf.BLADERF_RF_NIOS_FAILURE_LO_READBACK: 'lo_readback',
        cbladerf.BLADERF_RF_NIOS_FAILURE_TX_QUAD_CALIBRATION:
            'tx_quad_calibration',
        cbladerf.BLADERF_RF_NIOS_FAILURE_RFIC_FAULTED: 'rfic_faulted',
        cbladerf.BLADERF_RF_NIOS_FAILURE_SCHEDULE: 'schedule',
        cbladerf.BLADERF_RF_NIOS_FAILURE_TIMER_STOPPED: 'timer_stopped',
        cbladerf.BLADERF_RF_NIOS_FAILURE_INTERNAL: 'internal',
    }
    return names.get(rfic_status, 'unknown')


def PYBLADERF_CHANNEL_RX(channel: int) -> int:
    return (((channel) << 1) | 0x0)

def PYBLADERF_CHANNEL_TX(channel: int) -> int:
    return (((channel) << 1) | 0x1)

def PYBLADERF_CHANNEL_IS_TX(channel: int) -> bool:
    return bool(channel & 1)

def PYBLADERF_CHANNEL_IS_RX(channel: int) -> bool:
    return not (channel & 1)

def _validate_rx_channel(channel, name: str = 'channel') -> int:
    channel = _validate_channel(channel, name)
    if channel not in (0, 2):
        raise ValueError(f'{name} must be RX1 (0) or RX2 (2)')
    return channel

def _validate_channel(channel, name: str = 'channel') -> int:
    if not _is_integer_value(channel) or channel < 0 or channel > 3:
        raise ValueError(f'{name} must be a bladeRF channel ID (0..3)')
    return int(channel)

PYBLADERF_CHANNEL_INVALID = -1
PYBLADERF_DIRECTION_MASK = 0x1

PYBLADERF_RETUNE_NOW = <uint64_t> 0
PYBLADERF_QUICK_TUNE_PROFILE_LEN = cbladerf.BLADERF_QUICK_TUNE_PROFILE_LEN
PYBLADERF_QUICK_TUNE_NIOS_SLOTS = cbladerf.BLADERF_QUICK_TUNE_NIOS_SLOTS

PYBLADERF_RX_SWEEP_SUCCESS = cbladerf.BLADERF_RX_SWEEP_SUCCESS
PYBLADERF_RX_SWEEP_FAILED = cbladerf.BLADERF_RX_SWEEP_FAILED
PYBLADERF_RX_SWEEP_LOST = cbladerf.BLADERF_RX_SWEEP_LOST
PYBLADERF_RX_SWEEP_CANCELLED = cbladerf.BLADERF_RX_SWEEP_CANCELLED
PYBLADERF_RX_SWEEP_END = cbladerf.BLADERF_RX_SWEEP_END
PYBLADERF_RX_SWEEP_F_EXECUTED_VALID = cbladerf.BLADERF_RX_SWEEP_F_EXECUTED_VALID
PYBLADERF_RX_SWEEP_F_PLL_LOCKED = cbladerf.BLADERF_RX_SWEEP_F_PLL_LOCKED
PYBLADERF_RX_SWEEP_F_READBACK_MISMATCH = cbladerf.BLADERF_RX_SWEEP_F_READBACK_MISMATCH
PYBLADERF_RX_SWEEP_F_CERTIFIED = cbladerf.BLADERF_RX_SWEEP_F_CERTIFIED
PYBLADERF_RX_SWEEP_F_READBACK_VALID = cbladerf.BLADERF_RX_SWEEP_F_READBACK_VALID
PYBLADERF_RX_SWEEP_QUEUE_DEPTH = cbladerf.BLADERF_RX_SWEEP_QUEUE_DEPTH
PYBLADERF_RF_EVT_RX_SWEEP_BEGIN = cbladerf.BLADERF_RF_EVT_RX_SWEEP_BEGIN
PYBLADERF_RF_EVT_RX_SWEEP_END = cbladerf.BLADERF_RF_EVT_RX_SWEEP_END
PYBLADERF_RX_GAIN_TABLE_REGION_0_END_HZ = cbladerf.BLADERF_RX_GAIN_TABLE_REGION_0_END_HZ
PYBLADERF_RX_GAIN_TABLE_REGION_1_END_HZ = cbladerf.BLADERF_RX_GAIN_TABLE_REGION_1_END_HZ

_RX_SWEEP_RECORD_FIELDS = (
    'sequence', 'status', 'flags', 'failure_stage', 'nios_profile',
    'frequency', 'readback_frequency', 'scheduled_timestamp',
    'executed_timestamp', 'certified_start',
)
_RX_SWEEP_FIELD_MAX = {
    'sequence': 0xFFFFFFFF, 'status': 0xFF, 'flags': 0xFF,
    'failure_stage': 0xFF, 'nios_profile': 0xFFFF,
}


cdef dict _rx_sweep_record_dict(const cbladerf.bladerf_rx_sweep_record *record):
    return {
        'sequence': record.sequence,
        'status': record.status,
        'flags': record.flags,
        'failure_stage': record.failure_stage,
        'nios_profile': record.nios_profile,
        'frequency': record.frequency,
        'readback_frequency': record.readback_frequency,
        'scheduled_timestamp': record.scheduled_timestamp,
        'executed_timestamp': record.executed_timestamp,
        'certified_start': record.certified_start,
        'certified': (record.flags & cbladerf.BLADERF_RX_SWEEP_F_CERTIFIED) != 0,
    }



def pybladerf_rx_gain_table_region(frequency) -> int:
    '''AD9361 RX gain-table region (0, 1, 2) of an LO frequency in Hz.'''
    cdef uint64_t c_frequency
    if not _is_integer_value(frequency) or not 0 <= frequency <= 0xFFFFFFFFFFFFFFFF:
        raise ValueError('frequency must fit uint64')
    c_frequency = frequency
    cdef unsigned int region
    with nogil:
        region = cbladerf.bladerf_rx_gain_table_region(c_frequency)
    return region

def pybladerf_rx_sweep_label(records, timestamp):
    '''Index of the record that certifies the sample at `timestamp`, or None.

    `records` are dicts from PyBladerfDevice.pybladerf_rx_sweep_completions()
    in sequence order; the rule is libbladeRF's bladerf_rx_sweep_label().'''
    cdef cbladerf.bladerf_rx_sweep_record *c_records
    cdef unsigned int count
    cdef unsigned int index = 0
    cdef unsigned int i
    cdef uint64_t c_timestamp
    cdef c_bool certified
    records = list(records)
    if not _is_integer_value(timestamp) or not 0 <= timestamp <= 0xFFFFFFFFFFFFFFFF:
        raise ValueError('timestamp must fit uint64')
    count = len(records)
    if count == 0:
        return None
    c_records = <cbladerf.bladerf_rx_sweep_record *> malloc(count * sizeof(cbladerf.bladerf_rx_sweep_record))
    if c_records == NULL:
        raise MemoryError('Unable to allocate RX sweep records')
    try:
        memset(c_records, 0, count * sizeof(cbladerf.bladerf_rx_sweep_record))
        for i in range(count):
            record = records[i]
            for name in _RX_SWEEP_RECORD_FIELDS:
                value = record[name]
                if not _is_integer_value(value) or value < 0 or \
                        value > _RX_SWEEP_FIELD_MAX.get(name, 0xFFFFFFFFFFFFFFFF):
                    raise ValueError(f'record {i} field {name} out of range')
            c_records[i].sequence = record['sequence']
            c_records[i].status = record['status']
            c_records[i].flags = record['flags']
            c_records[i].failure_stage = record['failure_stage']
            c_records[i].nios_profile = record['nios_profile']
            c_records[i].frequency = record['frequency']
            c_records[i].readback_frequency = record['readback_frequency']
            c_records[i].scheduled_timestamp = record['scheduled_timestamp']
            c_records[i].executed_timestamp = record['executed_timestamp']
            c_records[i].certified_start = record['certified_start']
        c_timestamp = timestamp
        with nogil:
            certified = cbladerf.bladerf_rx_sweep_label(c_records, count, c_timestamp, &index)
        return int(index) if certified else None
    finally:
        free(c_records)

PYBLADERF_META_STATUS_OVERRUN = (1 << 0)
PYBLADERF_META_STATUS_UNDERRUN = (1 << 1)
PYBLADERF_META_FLAG_TX_BURST_START = (1 << 0)
PYBLADERF_META_FLAG_TX_BURST_END = (1 << 1)
PYBLADERF_META_FLAG_TX_NOW = (1 << 2)
PYBLADERF_META_FLAG_TX_UPDATE_TIMESTAMP = (1 << 3)
PYBLADERF_META_FLAG_RX_NOW = (1 << 31)
PYBLADERF_META_FLAG_RX_HW_UNDERFLOW = (1 << 0)
PYBLADERF_META_FLAG_RX_HW_MINIEXP1 = (1 << 16)
PYBLADERF_META_FLAG_RX_HW_MINIEXP2 = (1 << 17)

cdef void *PYBLADERF_STREAM_SHUTDOWN = <void*> NULL
cdef void *PYBLADERF_STREAM_NO_DATA = <void*> cbladerf.BLADERF_STREAM_NO_DATA
cdef int PYBLADERF_CALLBACK_ERROR = cbladerf.BLADERF_ERR_CALLBACK
cdef void *PYBLADERF_STREAM_REUSE_BUFFER = <void*> cbladerf.BLADERF_STREAM_REUSE_BUFFER

PYBLADERF_TRIGGER_REG_ARM = <uint8_t> (1 << 0)
PYBLADERF_TRIGGER_REG_FIRE = <uint8_t> (1 << 1)
PYBLADERF_TRIGGER_REG_MASTER = <uint8_t> (1 << 2)
PYBLADERF_TRIGGER_REG_LINE = <uint8_t> (1 << 3)

# ---- ERROR ---- #
class PYBLADERF_ERR(Exception):
    def __init__(self, message, code):
        super().__init__(message + f' failed: {cbladerf.bladerf_strerror(code).decode("utf-8")} ({code})')
        self.code = code

class PYBLADERF_ERR_UNEXPECTED(PYBLADERF_ERR):
    '''An unexpected failure occurred'''

class PYBLADERF_ERR_RANGE(PYBLADERF_ERR):
    '''Provided parameter is out of range'''

class PYBLADERF_ERR_INVAL(PYBLADERF_ERR):
    '''Invalid operation/parameter'''

class PYBLADERF_ERR_MEM(PYBLADERF_ERR):
    '''Memory allocation error'''

class PYBLADERF_ERR_IO(PYBLADERF_ERR):
    '''File/Device I/O error'''

class PYBLADERF_ERR_TIMEOUT(PYBLADERF_ERR):
    '''Operation timed out'''

class PYBLADERF_ERR_NODEV(PYBLADERF_ERR):
    '''No device(s) available'''

class PYBLADERF_ERR_UNSUPPORTED(PYBLADERF_ERR):
    '''Operation not supported'''

class PYBLADERF_ERR_MISALIGNED(PYBLADERF_ERR):
    '''Misaligned flash access'''

class PYBLADERF_ERR_CHECKSUM(PYBLADERF_ERR):
    '''Invalid checksum'''

class PYBLADERF_ERR_NO_FILE(PYBLADERF_ERR):
    '''File not found'''

class PYBLADERF_ERR_UPDATE_FPGA(PYBLADERF_ERR):
    '''An FPGA update is required'''

class PYBLADERF_ERR_UPDATE_FW(PYBLADERF_ERR):
    '''A firmware update is requied'''

class PYBLADERF_ERR_TIME_PAST(PYBLADERF_ERR):
    '''Requested timestamp is in the past'''

class PYBLADERF_ERR_QUEUE_FULL(PYBLADERF_ERR):
    '''Could not enqueue data into full queue'''

class PYBLADERF_ERR_FPGA_OP(PYBLADERF_ERR):
    '''An FPGA operation reported failure'''

class PYBLADERF_ERR_PERMISSION(PYBLADERF_ERR):
    '''Insufficient permissions for the requested operation'''

class PYBLADERF_ERR_WOULD_BLOCK(PYBLADERF_ERR):
    '''Operation would block, but has been requested to be non-blocking. This indicates to a caller that it may need to retry the operation later'''

class PYBLADERF_ERR_NOT_INIT(PYBLADERF_ERR):
    '''Device insufficiently initialized for operation'''

class PYBLADERF_ERR_ABORTED(PYBLADERF_ERR):
    '''Operation aborted because the device is closing'''

class PYBLADERF_ERR_RX_HOST_STARVED(PYBLADERF_ERR):
    '''RX transition failed: the host did not drain samples (FPGA GPIF timeout). Data lost, device healthy, a new transition recovers'''

cdef dict PYBLADERF_ERROR_MAP = {
    -1: PYBLADERF_ERR_UNEXPECTED,
    -2: PYBLADERF_ERR_RANGE,
    -3: PYBLADERF_ERR_INVAL,
    -4: PYBLADERF_ERR_MEM,
    -5: PYBLADERF_ERR_IO,
    -6: PYBLADERF_ERR_TIMEOUT,
    -7: PYBLADERF_ERR_NODEV,
    -8: PYBLADERF_ERR_UNSUPPORTED,
    -9: PYBLADERF_ERR_MISALIGNED,
    -10: PYBLADERF_ERR_CHECKSUM,
    -11: PYBLADERF_ERR_NO_FILE,
    -12: PYBLADERF_ERR_UPDATE_FPGA,
    -13: PYBLADERF_ERR_UPDATE_FW,
    -14: PYBLADERF_ERR_TIME_PAST,
    -15: PYBLADERF_ERR_QUEUE_FULL,
    -16: PYBLADERF_ERR_FPGA_OP,
    -17: PYBLADERF_ERR_PERMISSION,
    -18: PYBLADERF_ERR_WOULD_BLOCK,
    -19: PYBLADERF_ERR_NOT_INIT,
    cbladerf.BLADERF_ERR_ABORTED: PYBLADERF_ERR_ABORTED,
    cbladerf.BLADERF_ERR_RX_HOST_STARVED: PYBLADERF_ERR_RX_HOST_STARVED,
}

def raise_error(message: str, err: int) -> None:
    if err < 0:
        error_class = PYBLADERF_ERROR_MAP.get(err, PYBLADERF_ERR)
        raise error_class(message, err)

def _dispatch_rf_events_then_raise(device, message: str, err: int) -> None:
    """Deliver invalidation events before exposing a native setter failure."""
    device.pybladerf_dispatch_rf_events()
    raise_error(message, err)

# ---- ENUM ---- #
class pybladerf_backend(IntEnum):
    PYBLADERF_BACKEND_ANY = cbladerf.BLADERF_BACKEND_ANY
    PYBLADERF_BACKEND_LINUX = cbladerf.BLADERF_BACKEND_LINUX
    PYBLADERF_BACKEND_LIBUSB = cbladerf.BLADERF_BACKEND_LIBUSB
    PYBLADERF_BACKEND_CYPRESS = cbladerf.BLADERF_BACKEND_CYPRESS
    PYBLADERF_BACKEND_DUMMY = cbladerf.BLADERF_BACKEND_DUMMY

    def __str__(self) -> str:
        return self.name

class pybladerf_fpga_size(IntEnum):
    PYBLADERF_FPGA_UNKNOWN = cbladerf.BLADERF_FPGA_UNKNOWN
    PYBLADERF_FPGA_40KLE = cbladerf.BLADERF_FPGA_40KLE
    PYBLADERF_FPGA_115KLE = cbladerf.BLADERF_FPGA_115KLE
    PYBLADERF_FPGA_A4 = cbladerf.BLADERF_FPGA_A4
    PYBLADERF_FPGA_A5 = cbladerf.BLADERF_FPGA_A5
    PYBLADERF_FPGA_A9 = cbladerf.BLADERF_FPGA_A9

    def __str__(self) -> str:
        return self.name

class pybladerf_dev_speed(IntEnum):
    PYBLADERF_DEVICE_SPEED_UNKNOWN = cbladerf.BLADERF_DEVICE_SPEED_UNKNOWN
    PYBLADERF_DEVICE_SPEED_HIGH = cbladerf.BLADERF_DEVICE_SPEED_HIGH
    PYBLADERF_DEVICE_SPEED_SUPER = cbladerf.BLADERF_DEVICE_SPEED_SUPER

    def __str__(self) -> str:
        if self.value == pybladerf_dev_speed.PYBLADERF_DEVICE_SPEED_HIGH:
            return 'HighSpeed'
        elif self.value == pybladerf_dev_speed.PYBLADERF_DEVICE_SPEED_SUPER:
            return 'SuperSpeed'
        else:
            return 'Unknown'

class pybladerf_fpga_source(IntEnum):
    PYBLADERF_FPGA_SOURCE_UNKNOWN = cbladerf.BLADERF_FPGA_SOURCE_UNKNOWN
    PYBLADERF_FPGA_SOURCE_FLASH = cbladerf.BLADERF_FPGA_SOURCE_FLASH
    PYBLADERF_FPGA_SOURCE_HOST = cbladerf.BLADERF_FPGA_SOURCE_HOST

    def __str__(self) -> str:
        return self.name

class pybladerf_direction(IntEnum):
    PYBLADERF_RX = cbladerf.BLADERF_RX
    PYBLADERF_TX = cbladerf.BLADERF_TX

    def __str__(self) -> str:
        return self.name

class pybladerf_channel_layout(IntEnum):
    PYBLADERF_RX_X1 = cbladerf.BLADERF_RX_X1
    PYBLADERF_TX_X1 = cbladerf.BLADERF_TX_X1
    PYBLADERF_RX_X2 = cbladerf.BLADERF_RX_X2
    PYBLADERF_TX_X2 = cbladerf.BLADERF_TX_X2

    def __str__(self) -> str:
        return self.name

class pybladerf_gain_mode(IntEnum):
    PYBLADERF_GAIN_DEFAULT = cbladerf.BLADERF_GAIN_DEFAULT
    PYBLADERF_GAIN_MGC = cbladerf.BLADERF_GAIN_MGC
    PYBLADERF_GAIN_FASTATTACK_AGC = cbladerf.BLADERF_GAIN_FASTATTACK_AGC
    PYBLADERF_GAIN_SLOWATTACK_AGC = cbladerf.BLADERF_GAIN_SLOWATTACK_AGC
    PYBLADERF_GAIN_HYBRID_AGC = cbladerf.BLADERF_GAIN_HYBRID_AGC

    def __str__(self) -> str:
        return self.name

class pybladerf_loopback(IntEnum):
    PYBLADERF_LB_NONE = cbladerf.BLADERF_LB_NONE
    PYBLADERF_LB_FIRMWARE = cbladerf.BLADERF_LB_FIRMWARE
    PYBLADERF_LB_BB_TXLPF_RXVGA2 = cbladerf.BLADERF_LB_BB_TXLPF_RXVGA2
    PYBLADERF_LB_BB_TXVGA1_RXVGA2 = cbladerf.BLADERF_LB_BB_TXVGA1_RXVGA2
    PYBLADERF_LB_BB_TXLPF_RXLPF = cbladerf.BLADERF_LB_BB_TXLPF_RXLPF
    PYBLADERF_LB_BB_TXVGA1_RXLPF = cbladerf.BLADERF_LB_BB_TXVGA1_RXLPF
    PYBLADERF_LB_RF_LNA1 = cbladerf.BLADERF_LB_RF_LNA1
    PYBLADERF_LB_RF_LNA2 = cbladerf.BLADERF_LB_RF_LNA2
    PYBLADERF_LB_RF_LNA3 = cbladerf.BLADERF_LB_RF_LNA3
    PYBLADERF_LB_RFIC_BIST = cbladerf.BLADERF_LB_RFIC_BIST

    def __str__(self) -> str:
        return self.name

class pybladerf_bist_tone_mode(IntEnum):
    PYBLADERF_BIST_TONE_DISABLE = cbladerf.BLADERF_BIST_TONE_DISABLE
    PYBLADERF_BIST_TONE_TX = cbladerf.BLADERF_BIST_TONE_TX
    PYBLADERF_BIST_TONE_RX = cbladerf.BLADERF_BIST_TONE_RX

    def __str__(self) -> str:
        return self.name

class pybladerf_trigger_role(IntEnum):
    PYBLADERF_TRIGGER_ROLE_INVALID = cbladerf.BLADERF_TRIGGER_ROLE_INVALID
    PYBLADERF_TRIGGER_ROLE_DISABLED = cbladerf.BLADERF_TRIGGER_ROLE_DISABLED
    PYBLADERF_TRIGGER_ROLE_MASTER = cbladerf.BLADERF_TRIGGER_ROLE_MASTER
    PYBLADERF_TRIGGER_ROLE_SLAVE = cbladerf.BLADERF_TRIGGER_ROLE_SLAVE

    def __str__(self) -> str:
        return self.name

class pybladerf_trigger_signal(IntEnum):
    PYBLADERF_TRIGGER_INVALID = cbladerf.BLADERF_TRIGGER_INVALID
    PYBLADERF_TRIGGER_J71_4 = cbladerf.BLADERF_TRIGGER_J71_4
    PYBLADERF_TRIGGER_J51_1 = cbladerf.BLADERF_TRIGGER_J51_1
    PYBLADERF_TRIGGER_MINI_EXP_1 = cbladerf.BLADERF_TRIGGER_MINI_EXP_1
    PYBLADERF_TRIGGER_USER_0 = cbladerf.BLADERF_TRIGGER_USER_0
    PYBLADERF_TRIGGER_USER_1 = cbladerf.BLADERF_TRIGGER_USER_1
    PYBLADERF_TRIGGER_USER_2 = cbladerf.BLADERF_TRIGGER_USER_2
    PYBLADERF_TRIGGER_USER_3 = cbladerf.BLADERF_TRIGGER_USER_3
    PYBLADERF_TRIGGER_USER_4 = cbladerf.BLADERF_TRIGGER_USER_4
    PYBLADERF_TRIGGER_USER_5 = cbladerf.BLADERF_TRIGGER_USER_5
    PYBLADERF_TRIGGER_USER_6 = cbladerf.BLADERF_TRIGGER_USER_6
    PYBLADERF_TRIGGER_USER_7 = cbladerf.BLADERF_TRIGGER_USER_7

    def __str__(self) -> str:
        return self.name

class pybladerf_rx_mux(IntEnum):
    PYBLADERF_RX_MUX_INVALID = cbladerf.BLADERF_RX_MUX_INVALID
    PYBLADERF_RX_MUX_BASEBAND = cbladerf.BLADERF_RX_MUX_BASEBAND
    PYBLADERF_RX_MUX_12BIT_COUNTER = cbladerf.BLADERF_RX_MUX_12BIT_COUNTER
    PYBLADERF_RX_MUX_32BIT_COUNTER = cbladerf.BLADERF_RX_MUX_32BIT_COUNTER
    PYBLADERF_RX_MUX_DIGITAL_LOOPBACK = cbladerf.BLADERF_RX_MUX_DIGITAL_LOOPBACK

    def __str__(self) -> str:
        return self.name

class pybladerf_stream_state(IntEnum):
    STREAM_IDLE = cbladerf.STREAM_IDLE
    STREAM_RUNNING = cbladerf.STREAM_RUNNING
    STREAM_SHUTTING_DOWN = cbladerf.STREAM_SHUTTING_DOWN
    STREAM_DONE = cbladerf.STREAM_DONE

    def __str__(self) -> str:
        return self.name

class pybladerf_correction(IntEnum):
    PYBLADERF_CORR_DCOFF_I = cbladerf.BLADERF_CORR_DCOFF_I
    PYBLADERF_CORR_DCOFF_Q = cbladerf.BLADERF_CORR_DCOFF_Q
    PYBLADERF_CORR_PHASE = cbladerf.BLADERF_CORR_PHASE
    PYBLADERF_CORR_GAIN = cbladerf.BLADERF_CORR_GAIN

    def __str__(self) -> str:
        return self.name

class pybladerf_format(IntEnum):
    PYBLADERF_FORMAT_SC16_Q11 = cbladerf.BLADERF_FORMAT_SC16_Q11
    PYBLADERF_FORMAT_SC16_Q11_PACKED = cbladerf.BLADERF_FORMAT_SC16_Q11_PACKED
    PYBLADERF_FORMAT_SC16_Q11_META = cbladerf.BLADERF_FORMAT_SC16_Q11_META
    PYBLADERF_FORMAT_PACKET_META = cbladerf.BLADERF_FORMAT_PACKET_META
    PYBLADERF_FORMAT_SC8_Q7 = cbladerf.BLADERF_FORMAT_SC8_Q7
    PYBLADERF_FORMAT_SC8_Q7_META = cbladerf.BLADERF_FORMAT_SC8_Q7_META

    def __str__(self) -> str:
        return self.name

class pybladerf_vctcxo_tamer_mode(IntEnum):
    PYBLADERF_VCTCXO_TAMER_INVALID = cbladerf.BLADERF_VCTCXO_TAMER_INVALID
    PYBLADERF_VCTCXO_TAMER_DISABLED = cbladerf.BLADERF_VCTCXO_TAMER_DISABLED
    PYBLADERF_VCTCXO_TAMER_1_PPS = cbladerf.BLADERF_VCTCXO_TAMER_1_PPS
    PYBLADERF_VCTCXO_TAMER_10_MHZ = cbladerf.BLADERF_VCTCXO_TAMER_10_MHZ

    def __str__(self) -> str:
        return self.name

class pybladerf_tuning_mode(IntEnum):
    PYBLADERF_TUNING_MODE_INVALID = cbladerf.BLADERF_TUNING_MODE_INVALID
    PYBLADERF_TUNING_MODE_HOST = cbladerf.BLADERF_TUNING_MODE_HOST
    PYBLADERF_TUNING_MODE_FPGA = cbladerf.BLADERF_TUNING_MODE_FPGA

    def __str__(self) -> str:
        return self.name

class pybladerf_feature(IntEnum):
    PYBLADERF_FEATURE_DEFAULT = cbladerf.BLADERF_FEATURE_DEFAULT
    PYBLADERF_FEATURE_OVERSAMPLE = cbladerf.BLADERF_FEATURE_OVERSAMPLE

    def __str__(self) -> str:
        return self.name

class pybladerf_log_level(IntEnum):
    PYBLADERF_LOG_LEVEL_VERBOSE = cbladerf.BLADERF_LOG_LEVEL_VERBOSE
    PYBLADERF_LOG_LEVEL_DEBUG = cbladerf.BLADERF_LOG_LEVEL_DEBUG
    PYBLADERF_LOG_LEVEL_INFO = cbladerf.BLADERF_LOG_LEVEL_INFO
    PYBLADERF_LOG_LEVEL_WARNING = cbladerf.BLADERF_LOG_LEVEL_WARNING
    PYBLADERF_LOG_LEVEL_ERROR = cbladerf.BLADERF_LOG_LEVEL_ERROR
    PYBLADERF_LOG_LEVEL_CRITICAL = cbladerf.BLADERF_LOG_LEVEL_CRITICAL
    PYBLADERF_LOG_LEVEL_SILENT = cbladerf.BLADERF_LOG_LEVEL_SILENT

    def __str__(self) -> str:
        return self.name

class pybladerf_rfic_rxfir(IntEnum):
    PYBLADERF_RFIC_RXFIR_BYPASS = cbladerf.BLADERF_RFIC_RXFIR_BYPASS
    PYBLADERF_RFIC_RXFIR_CUSTOM = cbladerf.BLADERF_RFIC_RXFIR_CUSTOM
    PYBLADERF_RFIC_RXFIR_DEC1 = cbladerf.BLADERF_RFIC_RXFIR_DEC1
    PYBLADERF_RFIC_RXFIR_DEC2 = cbladerf.BLADERF_RFIC_RXFIR_DEC2
    PYBLADERF_RFIC_RXFIR_DEC4 = cbladerf.BLADERF_RFIC_RXFIR_DEC4

    def __str__(self) -> str:
        return self.name

class pybladerf_rfic_txfir(IntEnum):
    PYBLADERF_RFIC_TXFIR_BYPASS = cbladerf.BLADERF_RFIC_TXFIR_BYPASS
    PYBLADERF_RFIC_TXFIR_CUSTOM = cbladerf.BLADERF_RFIC_TXFIR_CUSTOM
    PYBLADERF_RFIC_TXFIR_INT1 = cbladerf.BLADERF_RFIC_TXFIR_INT1
    PYBLADERF_RFIC_TXFIR_INT2 = cbladerf.BLADERF_RFIC_TXFIR_INT2
    PYBLADERF_RFIC_TXFIR_INT4 = cbladerf.BLADERF_RFIC_TXFIR_INT4

    def __str__(self) -> str:
        return self.name

class pybladerf_power_sources(IntEnum):
    PYBLADERF_UNKNOWN = cbladerf.BLADERF_UNKNOWN
    PYBLADERF_PS_DC = cbladerf.BLADERF_PS_DC
    PYBLADERF_PS_USB_VBUS = cbladerf.BLADERF_PS_USB_VBUS

    def __str__(self) -> str:
        return self.name

class pybladerf_clock_select(IntEnum):
    PYCLOCK_SELECT_ONBOARD = cbladerf.CLOCK_SELECT_ONBOARD
    PYCLOCK_SELECT_EXTERNAL = cbladerf.CLOCK_SELECT_EXTERNAL

    def __str__(self) -> str:
        return self.name

class pybladerf_pmic_register(IntEnum):
    PYBLADERF_PMIC_CONFIGURATION = cbladerf.BLADERF_PMIC_CONFIGURATION
    PYBLADERF_PMIC_VOLTAGE_SHUNT = cbladerf.BLADERF_PMIC_VOLTAGE_SHUNT
    PYBLADERF_PMIC_VOLTAGE_BUS = cbladerf.BLADERF_PMIC_VOLTAGE_BUS
    PYBLADERF_PMIC_POWER = cbladerf.BLADERF_PMIC_POWER
    PYBLADERF_PMIC_CURRENT = cbladerf.BLADERF_PMIC_CURRENT
    PYBLADERF_PMIC_CALIBRATION = cbladerf.BLADERF_PMIC_CALIBRATION

    def __str__(self) -> str:
        return self.name

class pybladerf_sweep_style(IntEnum):
    PYBLADERF_SWEEP_STYLE_LINEAR = 0
    PYBLADERF_SWEEP_STYLE_INTERLEAVED = 1

    def __str__(self) -> str:
        return self.name

# ---- STRUCT ---- #
cdef class pybladerf_devinfo:

    def __init__(self,
                 backend: pybladerf_backend = pybladerf_backend.PYBLADERF_BACKEND_ANY,
                 serial: str = 'ANY',
                 usb_bus: int = 255,
                 usb_addr: int = 255,
                 instance: int = 4294967295,
                 manufacturer: str = 'unknown',
                 product: str = 'unknown') -> None:

        self.__bladerf_devinfo = <cbladerf.bladerf_devinfo*> malloc(sizeof(cbladerf.bladerf_devinfo))
        if self.__bladerf_devinfo == NULL:
            raise MemoryError('Unable to allocate bladeRF device info')
        memset(self.__bladerf_devinfo, 0, sizeof(cbladerf.bladerf_devinfo))
        memset(self.__bladerf_devinfo.serial, 0, cbladerf.BLADERF_SERIAL_LENGTH)
        memset(self.__bladerf_devinfo.product, 0, cbladerf.BLADERF_DESCRIPTION_LENGTH)
        memset(self.__bladerf_devinfo.manufacturer, 0, cbladerf.BLADERF_DESCRIPTION_LENGTH)

        self.backend = backend
        self.serial = serial
        self.usb_bus = usb_bus
        self.usb_addr = usb_addr
        self.instance = instance
        self.manufacturer = manufacturer
        self.product = product

    def __dealloc__(self):
        if self.__bladerf_devinfo != NULL:
            free(self.__bladerf_devinfo)

    def __str__(self) -> str:
        if self.__bladerf_devinfo != NULL:
            return f'{cbladerf.bladerf_backend_str(self.backend).decode("utf-8")}:device={self.usb_bus}:{self.usb_addr} instance={self.instance} serial={self.serial}'
        return ''

    property backend:
        def __get__(self) -> pybladerf_backend:
            if self.__bladerf_devinfo != NULL:
                return pybladerf_backend(self.__bladerf_devinfo[0].backend)

        def __set__(self, value: pybladerf_backend | None) -> None:
            if value is not None and self.__bladerf_devinfo != NULL:
                self.__bladerf_devinfo[0].backend = value

    property serial:
        def __get__(self) -> str:
            if self.__bladerf_devinfo != NULL:
                return self.__bladerf_devinfo[0].serial.decode('utf-8')

        def __set__(self, value: str | None) -> None:
            if value is not None and self.__bladerf_devinfo != NULL:
                strncpy(self.__bladerf_devinfo[0].serial, value.encode('utf-8'), cbladerf.BLADERF_SERIAL_LENGTH - 1)

    property usb_bus:
        def __get__(self) -> int:
            if self.__bladerf_devinfo != NULL:
                return self.__bladerf_devinfo[0].usb_bus

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_devinfo != NULL:
                value = _validate_integer_range(value, 0, 0xFF, 'usb_bus')
                self.__bladerf_devinfo[0].usb_bus = <uint8_t> value

    property usb_addr:
        def __get__(self) -> int:
            if self.__bladerf_devinfo != NULL:
                return self.__bladerf_devinfo[0].usb_addr

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_devinfo != NULL:
                value = _validate_integer_range(value, 0, 0xFF, 'usb_addr')
                self.__bladerf_devinfo[0].usb_addr = <uint8_t> value

    property instance:
        def __get__(self) -> int:
            if self.__bladerf_devinfo != NULL:
                return self.__bladerf_devinfo[0].instance

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_devinfo != NULL:
                value = _validate_integer_range(value, 0, 0xFFFFFFFF, 'instance')
                self.__bladerf_devinfo[0].instance = <unsigned int> value

    property manufacturer:
        def __get__(self) -> str:
            if self.__bladerf_devinfo != NULL:
                return self.__bladerf_devinfo[0].manufacturer.decode('utf-8')

        def __set__(self, value: str | None) -> None:
            if value is not None and self.__bladerf_devinfo != NULL:
                strncpy(self.__bladerf_devinfo[0].manufacturer, value.encode('utf-8'), cbladerf.BLADERF_DESCRIPTION_LENGTH - 1)

    property product:
        def __get__(self) -> str:
            if self.__bladerf_devinfo != NULL:
                return self.__bladerf_devinfo[0].product.decode('utf-8')

        def __set__(self, value: str | None) -> None:
            if value is not None and self.__bladerf_devinfo != NULL:
                strncpy(self.__bladerf_devinfo[0].product, value.encode('utf-8'), cbladerf.BLADERF_DESCRIPTION_LENGTH - 1)

    cdef cbladerf.bladerf_devinfo *get_ptr(self):
        return self.__bladerf_devinfo

    cdef cbladerf.bladerf_devinfo **get_double_ptr(self):
        return &self.__bladerf_devinfo

cdef class pybladerf_version:

    def __init__(self,
                 major: int | None = None,
                 minor: int | None = None,
                 patch: int | None = None,
                 describe: str | None = None) -> None:

        self.__bladerf_version = <cbladerf.bladerf_version*> malloc(sizeof(cbladerf.bladerf_version))
        if self.__bladerf_version == NULL:
            raise MemoryError('Unable to allocate bladeRF version')
        memset(self.__bladerf_version, 0, sizeof(cbladerf.bladerf_version))
        self.__describe_bytes = None

        self.major = major
        self.minor = minor
        self.patch = patch
        self.describe = describe

    def __dealloc__(self):
        if self.__bladerf_version != NULL:
            free(self.__bladerf_version)

    def __str__(self) -> str:
        if self.__bladerf_version != NULL:
            return f'{self.major}.{self.minor}.{self.patch} \"{self.describe}\"'
        return ''

    property major:
        def __get__(self) -> int:
            if self.__bladerf_version != NULL:
                return self.__bladerf_version[0].major

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_version != NULL:
                value = _validate_integer_range(value, 0, 0xFFFF, 'major')
                self.__bladerf_version[0].major = <uint16_t> value

    property minor:
        def __get__(self) -> int:
            if self.__bladerf_version != NULL:
                return self.__bladerf_version[0].minor

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_version != NULL:
                value = _validate_integer_range(value, 0, 0xFFFF, 'minor')
                self.__bladerf_version[0].minor = <uint16_t> value

    property patch:
        def __get__(self) -> int:
            if self.__bladerf_version != NULL:
                return self.__bladerf_version[0].patch

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_version != NULL:
                value = _validate_integer_range(value, 0, 0xFFFF, 'patch')
                self.__bladerf_version[0].patch = <uint16_t> value

    property describe:
        def __get__(self) -> str:
            if self.__bladerf_version != NULL:
                if self.__bladerf_version[0].describe == NULL:
                    return ''
                return self.__bladerf_version[0].describe.decode('utf-8')

        def __set__(self, value: str | None) -> None:
            if self.__bladerf_version != NULL:
                if value is None:
                    self.__describe_bytes = None
                    self.__bladerf_version[0].describe = NULL
                    return
                encoded_value = value.encode('utf-8')
                self.__describe_bytes = encoded_value
                self.__bladerf_version[0].describe = encoded_value

    cdef cbladerf.bladerf_version *get_ptr(self):
        return self.__bladerf_version

    cdef cbladerf.bladerf_version **get_double_ptr(self):
        return &self.__bladerf_version

cdef class pybladerf_trigger:

    def __init__(self,
                   channel: int | None = None,
                   role: pybladerf_trigger_role | None = None,
                   signal: pybladerf_trigger_signal | None = None,
                   options: int | None = None) -> None:

        self.__bladerf_trigger = <cbladerf.bladerf_trigger*> malloc(sizeof(cbladerf.bladerf_trigger))
        if self.__bladerf_trigger == NULL:
            raise MemoryError('Unable to allocate bladeRF trigger')
        memset(self.__bladerf_trigger, 0, sizeof(cbladerf.bladerf_trigger))

        self.channel = channel
        self.role = role
        self.signal = signal
        self.options = options

    def __dealloc__(self):
        if self.__bladerf_trigger != NULL:
            free(self.__bladerf_trigger)

    def __str__(self) -> str:
        if self.__bladerf_trigger != NULL:
            return f'channel:{self.channel} role:{self.role} signal:{self.signal} options:{self.options}'
        return ''

    property channel:
        def __get__(self) -> int:
            if self.__bladerf_trigger != NULL:
                return self.__bladerf_trigger[0].channel

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_trigger != NULL:
                value = _validate_integer_range(value, 0, 3, 'channel')
                self.__bladerf_trigger[0].channel = value

    property role:
        def __get__(self) -> pybladerf_trigger_role:
            if self.__bladerf_trigger != NULL:
                return pybladerf_trigger_role(self.__bladerf_trigger[0].role)

        def __set__(self, value: pybladerf_trigger_role | None) -> None:
            if value is not None and self.__bladerf_trigger != NULL:
                self.__bladerf_trigger[0].role = value

    property signal:
        def __get__(self) -> pybladerf_trigger_signal:
            if self.__bladerf_trigger != NULL:
                return pybladerf_trigger_signal(self.__bladerf_trigger[0].signal)

        def __set__(self, value: pybladerf_trigger_signal | None) -> None:
            if value is not None and self.__bladerf_trigger != NULL:
                self.__bladerf_trigger[0].signal = value

    property options:
        def __get__(self) -> int:
            if self.__bladerf_trigger != NULL:
                return self.__bladerf_trigger[0].options

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_trigger != NULL:
                value = _validate_integer_range(
                    value, 0, 0xFFFFFFFFFFFFFFFF, 'options')
                self.__bladerf_trigger[0].options = <uint64_t> value

    cdef cbladerf.bladerf_trigger *get_ptr(self):
        return self.__bladerf_trigger

    cdef cbladerf.bladerf_trigger **get_double_ptr(self):
        return &self.__bladerf_trigger

cdef class pybladerf_quick_tune:

    def __init__(self,
                 freqsel: int | None = None,
                 vcocap: int | None = None,
                 nint: int | None = None,
                 nfrac: int | None = None,
                 flags: int | None = None,
                 xb_gpio: int | None = None,
                 nios_profile: int | None = None,
                 rffe_profile: int | None = None,
                 port: int | None = None,
                 spdt: int | None = None) -> None:

        self.__bladerf_quick_tune = <cbladerf.bladerf_quick_tune*> malloc(sizeof(cbladerf.bladerf_quick_tune))
        if self.__bladerf_quick_tune == NULL:
            raise MemoryError('Unable to allocate bladeRF quick tune')
        memset(self.__bladerf_quick_tune, 0, sizeof(cbladerf.bladerf_quick_tune))

        self.freqsel = freqsel
        self.vcocap = vcocap
        self.nint = nint
        self.nfrac = nfrac
        self.flags = flags
        self.xb_gpio = xb_gpio
        self.nios_profile = nios_profile
        self.rffe_profile = rffe_profile
        self.port = port
        self.spdt = spdt

    def __dealloc__(self):
        if self.__bladerf_quick_tune != NULL:
            free(self.__bladerf_quick_tune)

    property freqsel:
        def __get__(self) -> int:
            if self.__bladerf_quick_tune != NULL:
                return self.__bladerf_quick_tune[0].freqsel

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_quick_tune != NULL:
                value = _validate_integer_range(value, 0, 0xFF, 'freqsel')
                self.__bladerf_quick_tune[0].freqsel = <uint8_t> value

    property vcocap:
        def __get__(self) -> int:
            if self.__bladerf_quick_tune != NULL:
                return self.__bladerf_quick_tune[0].vcocap

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_quick_tune != NULL:
                value = _validate_integer_range(value, 0, 0xFF, 'vcocap')
                self.__bladerf_quick_tune[0].vcocap = <uint8_t> value

    property nint:
        def __get__(self) -> int:
            if self.__bladerf_quick_tune != NULL:
                return self.__bladerf_quick_tune[0].nint

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_quick_tune != NULL:
                value = _validate_integer_range(value, 0, 0xFFFF, 'nint')
                self.__bladerf_quick_tune[0].nint = <uint16_t> value

    property nfrac:
        def __get__(self) -> int:
            if self.__bladerf_quick_tune != NULL:
                return self.__bladerf_quick_tune[0].nfrac

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_quick_tune != NULL:
                value = _validate_integer_range(value, 0, 0xFFFFFFFF, 'nfrac')
                self.__bladerf_quick_tune[0].nfrac = <uint32_t> value

    property flags:
        def __get__(self) -> int:
            if self.__bladerf_quick_tune != NULL:
                return self.__bladerf_quick_tune[0].flags

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_quick_tune != NULL:
                value = _validate_integer_range(value, 0, 0xFF, 'flags')
                self.__bladerf_quick_tune[0].flags = <uint8_t> value

    property xb_gpio:
        def __get__(self) -> int:
            if self.__bladerf_quick_tune != NULL:
                return self.__bladerf_quick_tune[0].xb_gpio

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_quick_tune != NULL:
                value = _validate_integer_range(value, 0, 0xFF, 'xb_gpio')
                self.__bladerf_quick_tune[0].xb_gpio = <uint8_t> value

    property nios_profile:
        def __get__(self) -> int:
            if self.__bladerf_quick_tune != NULL:
                return self.__bladerf_quick_tune[0].nios_profile

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_quick_tune != NULL:
                value = _validate_integer_range(value, 0, 0xFFFF, 'nios_profile')
                self.__bladerf_quick_tune[0].nios_profile = <uint16_t> value

    property rffe_profile:
        def __get__(self) -> int:
            if self.__bladerf_quick_tune != NULL:
                return self.__bladerf_quick_tune[0].rffe_profile

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_quick_tune != NULL:
                value = _validate_integer_range(value, 0, 0xFF, 'rffe_profile')
                self.__bladerf_quick_tune[0].rffe_profile = <uint8_t> value

    property port:
        def __get__(self) -> int:
            if self.__bladerf_quick_tune != NULL:
                return self.__bladerf_quick_tune[0].port

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_quick_tune != NULL:
                value = _validate_integer_range(value, 0, 0xFF, 'port')
                self.__bladerf_quick_tune[0].port = <uint8_t> value

    property spdt:
        def __get__(self) -> int:
            if self.__bladerf_quick_tune != NULL:
                return self.__bladerf_quick_tune[0].spdt

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_quick_tune != NULL:
                value = _validate_integer_range(value, 0, 0xFF, 'spdt')
                self.__bladerf_quick_tune[0].spdt = <uint8_t> value

    cdef cbladerf.bladerf_quick_tune *get_ptr(self):
        return self.__bladerf_quick_tune

    cdef cbladerf.bladerf_quick_tune **get_double_ptr(self):
        return &self.__bladerf_quick_tune

cdef class pybladerf_metadata:

    def __init__(self,
                 timestamp: int | None = None,
                 flags: int | None = None,
                 status: int | None = None,
                 actual_count: int | None = None) -> None:

        self.__bladerf_metadata = <cbladerf.bladerf_metadata*> malloc(sizeof(cbladerf.bladerf_metadata))
        if self.__bladerf_metadata == NULL:
            raise MemoryError('Unable to allocate bladeRF metadata')
        memset(self.__bladerf_metadata, 0, sizeof(cbladerf.bladerf_metadata))

        self.timestamp = timestamp
        self.flags = flags
        self.status = status
        self.actual_count = actual_count

    def __dealloc__(self):
        if self.__bladerf_metadata != NULL:
            free(self.__bladerf_metadata)

    def __str__(self) -> str:
        if self.__bladerf_metadata != NULL:
            return f'timestamp:{self.timestamp} flags:{self.flags} status:{self.status} actual_count:{self.actual_count}'
        return ''

    property timestamp:
        def __get__(self) -> int:
            if self.__bladerf_metadata != NULL:
                return self.__bladerf_metadata[0].timestamp

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_metadata != NULL:
                value = _validate_integer_range(value, 0, 0xFFFFFFFFFFFFFFFF, 'timestamp')
                self.__bladerf_metadata[0].timestamp = <uint64_t> value

    property flags:
        def __get__(self) -> int:
            if self.__bladerf_metadata != NULL:
                return self.__bladerf_metadata[0].flags

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_metadata != NULL:
                value = _validate_integer_range(value, 0, 0xFFFFFFFF, 'flags')
                self.__bladerf_metadata[0].flags = <uint32_t> value

    property status:
        def __get__(self) -> int:
            if self.__bladerf_metadata != NULL:
                return self.__bladerf_metadata[0].status

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_metadata != NULL:
                value = _validate_integer_range(value, 0, 0xFFFFFFFF, 'status')
                self.__bladerf_metadata[0].status = <uint32_t> value

    property actual_count:
        def __get__(self) -> int:
            if self.__bladerf_metadata != NULL:
                return self.__bladerf_metadata[0].actual_count

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_metadata != NULL:
                value = _validate_integer_range(value, 0, 0xFFFFFFFF, 'actual_count')
                self.__bladerf_metadata[0].actual_count = <unsigned int> value

    property rx_epoch_id:
        """FPGA RX epoch ID for epoch-tagged sample-META streams, or None."""
        def __get__(self) -> int | None:
            if (self.__bladerf_metadata != NULL and
                    self.__bladerf_metadata[0].rx_epoch_id_valid != 0):
                return self.__bladerf_metadata[0].rx_epoch_id
            return None

    property rx_clipping_flags:
        """Sticky ADC clipping bitmask: bit 0 RX1, bit 1 RX2."""
        def __get__(self) -> int:
            if self.__bladerf_metadata != NULL:
                return self.__bladerf_metadata[0].rx_clipping_flags
            return 0

    cdef cbladerf.bladerf_metadata *get_ptr(self):
        return self.__bladerf_metadata

    cdef cbladerf.bladerf_metadata **get_double_ptr(self):
        return &self.__bladerf_metadata

cdef class pybladerf_rf_switch_config:

    def __init__(self,
                 tx1_rfic_port: int | None = None,
                 tx1_spdt_port: int | None = None,
                 tx2_rfic_port: int | None = None,
                 tx2_spdt_port: int | None = None,
                 rx1_rfic_port: int | None = None,
                 rx1_spdt_port: int | None = None,
                 rx2_rfic_port: int | None = None,
                 rx2_spdt_port: int | None = None) -> None:

        self.__bladerf_rf_switch_config = <cbladerf.bladerf_rf_switch_config*> malloc(sizeof(cbladerf.bladerf_rf_switch_config))
        if self.__bladerf_rf_switch_config == NULL:
            raise MemoryError('Unable to allocate bladeRF RF switch config')
        memset(self.__bladerf_rf_switch_config, 0,
               sizeof(cbladerf.bladerf_rf_switch_config))

        self.tx1_rfic_port = tx1_rfic_port
        self.tx1_spdt_port = tx1_spdt_port
        self.tx2_rfic_port = tx2_rfic_port
        self.tx2_spdt_port = tx2_spdt_port
        self.rx1_rfic_port = rx1_rfic_port
        self.rx1_spdt_port = rx1_spdt_port
        self.rx2_rfic_port = rx2_rfic_port
        self.rx2_spdt_port = rx2_spdt_port

    def __dealloc__(self):
        if self.__bladerf_rf_switch_config != NULL:
            free(self.__bladerf_rf_switch_config)

    property tx1_rfic_port:
        def __get__(self) -> int:
            if self.__bladerf_rf_switch_config != NULL:
                return self.__bladerf_rf_switch_config[0].tx1_rfic_port

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_rf_switch_config != NULL:
                value = _validate_integer_range(value, 0, 0xFFFFFFFF, 'tx1_rfic_port')
                self.__bladerf_rf_switch_config[0].tx1_rfic_port = <uint32_t> value

    property tx1_spdt_port:
        def __get__(self) -> int:
            if self.__bladerf_rf_switch_config != NULL:
                return self.__bladerf_rf_switch_config[0].tx1_spdt_port

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_rf_switch_config != NULL:
                value = _validate_integer_range(value, 0, 0xFFFFFFFF, 'tx1_spdt_port')
                self.__bladerf_rf_switch_config[0].tx1_spdt_port = <uint32_t> value

    property tx2_rfic_port:
        def __get__(self) -> int:
            if self.__bladerf_rf_switch_config != NULL:
                return self.__bladerf_rf_switch_config[0].tx2_rfic_port

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_rf_switch_config != NULL:
                value = _validate_integer_range(value, 0, 0xFFFFFFFF, 'tx2_rfic_port')
                self.__bladerf_rf_switch_config[0].tx2_rfic_port = <uint32_t> value

    property tx2_spdt_port:
        def __get__(self) -> int:
            if self.__bladerf_rf_switch_config != NULL:
                return self.__bladerf_rf_switch_config[0].tx2_spdt_port

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_rf_switch_config != NULL:
                value = _validate_integer_range(value, 0, 0xFFFFFFFF, 'tx2_spdt_port')
                self.__bladerf_rf_switch_config[0].tx2_spdt_port = <uint32_t> value

    property rx1_rfic_port:
        def __get__(self) -> int:
            if self.__bladerf_rf_switch_config != NULL:
                return self.__bladerf_rf_switch_config[0].rx1_rfic_port

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_rf_switch_config != NULL:
                value = _validate_integer_range(value, 0, 0xFFFFFFFF, 'rx1_rfic_port')
                self.__bladerf_rf_switch_config[0].rx1_rfic_port = <uint32_t> value

    property rx1_spdt_port:
        def __get__(self) -> int:
            if self.__bladerf_rf_switch_config != NULL:
                return self.__bladerf_rf_switch_config[0].rx1_spdt_port

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_rf_switch_config != NULL:
                value = _validate_integer_range(value, 0, 0xFFFFFFFF, 'rx1_spdt_port')
                self.__bladerf_rf_switch_config[0].rx1_spdt_port = <uint32_t> value

    property rx2_rfic_port:
        def __get__(self) -> int:
            if self.__bladerf_rf_switch_config != NULL:
                return self.__bladerf_rf_switch_config[0].rx2_rfic_port

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_rf_switch_config != NULL:
                value = _validate_integer_range(value, 0, 0xFFFFFFFF, 'rx2_rfic_port')
                self.__bladerf_rf_switch_config[0].rx2_rfic_port = <uint32_t> value

    property rx2_spdt_port:
        def __get__(self) -> int:
            if self.__bladerf_rf_switch_config != NULL:
                return self.__bladerf_rf_switch_config[0].rx2_spdt_port

        def __set__(self, value: int | None) -> None:
            if value is not None and self.__bladerf_rf_switch_config != NULL:
                value = _validate_integer_range(value, 0, 0xFFFFFFFF, 'rx2_spdt_port')
                self.__bladerf_rf_switch_config[0].rx2_spdt_port = <uint32_t> value

    cdef cbladerf.bladerf_rf_switch_config *get_ptr(self):
        return self.__bladerf_rf_switch_config

    cdef cbladerf.bladerf_rf_switch_config **get_double_ptr(self):
        return &self.__bladerf_rf_switch_config

# ---- READONLY STRUCT ---- #
cdef class pybladerf_range:

    def __str__(self) -> str:
        if self.__bladerf_range != NULL:
            return f'min:{self.min} max:{self.max} step:{self.step} scale:{round(self.scale, 10)}'
        return ''

    property min:
        def __get__(self) -> int:
            if self.__bladerf_range != NULL:
                return self.__bladerf_range[0].min

    property max:
        def __get__(self) -> int:
            if self.__bladerf_range != NULL:
                return self.__bladerf_range[0].max

    property step:
        def __get__(self) -> int:
            if self.__bladerf_range != NULL:
                return self.__bladerf_range[0].step

    property scale:
        def __get__(self) -> float:
            if self.__bladerf_range != NULL:
                return self.__bladerf_range[0].scale

    cdef const cbladerf.bladerf_range *get_ptr(self):
        return self.__bladerf_range

    cdef const cbladerf.bladerf_range **get_double_ptr(self):
        return &self.__bladerf_range

cdef class pybladerf_stream:

    def __init__(self) -> None:
        self.idx = 0

    property layout:
        def __get__(self) -> pybladerf_channel_layout:
            if self.__bladerf_stream != NULL:
                return pybladerf_channel_layout(<cbladerf.bladerf_channel_layout> self.__bladerf_stream.layout)

    property data_format:
        def __get__(self) -> pybladerf_format:
            if self.__bladerf_stream != NULL:
                return pybladerf_format(<cbladerf.bladerf_format> self.__bladerf_stream.format)

    property transfer_timeout:
        def __get__(self) -> int:
            if self.__bladerf_stream != NULL:
                return <unsigned int> self.__bladerf_stream.transfer_timeout

    property samples_per_buffer:
        def __get__(self) -> int:
            if self.__bladerf_stream != NULL:
                return <size_t> self.__bladerf_stream.samples_per_buffer

    property num_buffers:
        def __get__(self) -> int:
            if self.__bladerf_stream != NULL:
                return <size_t> self.__bladerf_stream.num_buffers

    property state:
        def __get__(self) -> pybladerf_stream_state:
            if self.__bladerf_stream != NULL:
                return pybladerf_stream_state(<size_t> self.__bladerf_stream.state)

    property error_code:
        def __get__(self) -> str:
            if self.__bladerf_stream != NULL:
                return cbladerf.bladerf_strerror(<size_t> self.__bladerf_stream.error_code).decode('utf-8')

    cdef pybladerf_async_data get_async_data(self):
        if self.__bladerf_stream != NULL:
            return (<pybladerf_async_data*> self.__bladerf_stream.user_data)[0]

    cdef void *get_next_buffer_ptr(self):
        self.idx = (self.idx + 1) % self.num_buffers
        return self.__bladerf_stream.buffers[self.idx]

    cdef cbladerf.bladerf_stream *get_ptr(self):
        return self.__bladerf_stream

    cdef cbladerf.bladerf_stream **get_double_ptr(self):
        return &self.__bladerf_stream

# ---- WRAPPER ---- #
IF ANDROID:
    cdef class PyBladeRFDeviceList:
        cdef list __bladerf_device_list

        def __cinit__(self):
            self.__bladerf_device_list = get_bladerf_device_list()

        property device_count:
            def __get__(self):
                return len(self.__bladerf_device_list)

        property devstrs:
            def __get__(self) -> list[str]:
                return [f'libusb:instance={self.__bladerf_device_list[i][0]} serial={self.__bladerf_device_list[i][1]}' for i in range(self.device_count)]

        property backends:
            def __get__(self) -> list[pybladerf_backend]:
                return ['libusb' for i in range(self.device_count)]

        property serial_numbers:
            def __get__(self) -> list[str]:
                return [self.__bladerf_device_list[i][1] for i in range(self.device_count)]

        property usb_buses:
            def __get__(self) -> list[int]:
                return [255 for i in range(self.device_count)]

        property usb_addresses:
            def __get__(self) -> list[int]:
                return [255 for i in range(self.device_count)]

        property instances:
            def __get__(self) -> list[int]:
                return [self.__bladerf_device_list[i][0] for i in range(self.device_count)]

        property manufacturers:
            def __get__(self) -> list[str]:
                return [self.__bladerf_device_list[i][2] for i in range(self.device_count)]

        property products:
            def __get__(self) -> list[str]:
                return [self.__bladerf_device_list[i][3] for i in range(self.device_count)]
ELSE:
    cdef class PyBladeRFDeviceList:
        cdef cbladerf.bladerf_devinfo *__bladerf_device_list
        cdef int _device_count

        def __cinit__(self):
            with nogil:
                self._device_count = cbladerf.bladerf_get_device_list(&self.__bladerf_device_list)

        def __dealloc__(self):
            if self.__bladerf_device_list != NULL:
                cbladerf.bladerf_free_device_list(self.__bladerf_device_list)

        property device_count:
            def __get__(self) -> int:
                if self.__bladerf_device_list != NULL:
                    return self._device_count
                return 0

        property devstrs:
            def __get__(self) -> list[str]:
                return [f'{cbladerf.bladerf_backend_str(self.__bladerf_device_list[i].backend).decode("utf-8")}:device={self.__bladerf_device_list[i].usb_bus}:{self.__bladerf_device_list[i].usb_addr} instance={self.__bladerf_device_list[i].instance} serial={self.__bladerf_device_list[i].serial.decode("utf-8")}' for i in range(self.device_count)]

        property backends:
            def __get__(self) -> list[pybladerf_backend]:
                return [pybladerf_backend(self.__bladerf_device_list[i].backend) for i in range(self.device_count)]

        property serial_numbers:
            def __get__(self) -> list[str]:
                return [self.__bladerf_device_list[i].serial.decode('utf-8') for i in range(self.device_count)]

        property usb_buses:
            def __get__(self) -> list[int]:
                return [self.__bladerf_device_list[i].usb_bus for i in range(self.device_count)]

        property usb_addresses:
            def __get__(self) -> list[int]:
                return [self.__bladerf_device_list[i].usb_addr for i in range(self.device_count)]

        property instances:
            def __get__(self) -> list[int]:
                return [self.__bladerf_device_list[i].instance for i in range(self.device_count)]

        property manufacturers:
            def __get__(self) -> list[str]:
                return [self.__bladerf_device_list[i].manufacturer.decode('utf-8') for i in range(self.device_count)]

        property products:
            def __get__(self) -> list[str]:
                return [self.__bladerf_device_list[i].product.decode('utf-8') for i in range(self.device_count)]

@cython.boundscheck(False)
@cython.wraparound(False)
def _make_rx_callback_metadata(timestamp, flags, status, actual_count,
                               rx_epoch_id_valid, rx_epoch_id,
                               rx_clipping_flags, layout, num_samples):
    """Copy native RX metadata into a Python-owned callback snapshot."""
    return {
        'timestamp': int(timestamp),
        'flags': int(flags),
        'status': int(status),
        'actual_count': int(actual_count),
        'rx_epoch_id': int(rx_epoch_id) if rx_epoch_id_valid else None,
        'rx_epoch_id_valid': bool(rx_epoch_id_valid),
        'rx_clipping_flags': int(rx_clipping_flags),
        'layout': int(layout),
        'num_samples': int(num_samples),
    }


@cython.boundscheck(False)
@cython.wraparound(False)
cdef void *__rx_callback_SC16_Q11(cbladerf.bladerf *dev, cbladerf.bladerf_stream *stream, cbladerf.bladerf_metadata *meta, void *samples, size_t num_samples, void *user_data) noexcept nogil:
    global global_callbacks
    cdef pybladerf_async_data *async_data = <pybladerf_async_data*> user_data
    cdef uint8_t *buffer_ptr = <uint8_t*> samples
    cdef uint8_t *np_buffer_ptr

    with gil:
        pystream = <pybladerf_stream> async_data.pystream
        device = global_callbacks[<size_t> dev]['device']
        # RX validity/overrun events are produced on the native async path.
        # If a subscriber is still running on another thread, do not expose
        # IQ ahead of the event batch it is handling.
        try:
            if not device.pybladerf_invoke_stream_callback(
                    device.pybladerf_dispatch_rf_events):
                device.pybladerf_defer_rx_data_delivery()
                return PYBLADERF_STREAM_REUSE_BUFFER
            device.pybladerf_invoke_stream_callback(
                device.pybladerf_dispatch_deferred_rx_data_withheld)
            if device.pybladerf_rx_delivery_revoked():
                device.pybladerf_invoke_stream_callback(
                    device.pybladerf_dispatch_rx_data_withheld)
                return PYBLADERF_STREAM_REUSE_BUFFER
            if num_samples == 0:
                device.pybladerf_invoke_stream_callback(
                    device.pybladerf_dispatch_rx_data_withheld)
                return PYBLADERF_STREAM_REUSE_BUFFER
        except BaseException:
            # Never let a Python/native event-dispatch exception escape a
            # noexcept C callback or allow unannounced IQ through.
            stream.error_code = PYBLADERF_CALLBACK_ERROR
            return PYBLADERF_STREAM_SHUTDOWN

        try:
            if not device.pybladerf_begin_rx_data_delivery():
                return PYBLADERF_STREAM_REUSE_BUFFER
        except BaseException:
            stream.error_code = PYBLADERF_CALLBACK_ERROR
            return PYBLADERF_STREAM_SHUTDOWN

        try:
            np_buffer = np.empty(num_samples * 2, dtype=np.int16)
        except BaseException:
            device.pybladerf_end_rx_data_delivery()
            stream.error_code = PYBLADERF_CALLBACK_ERROR
            return PYBLADERF_STREAM_SHUTDOWN
        np_buffer_ptr = <uint8_t*> <uintptr_t> np_buffer.ctypes.data

        memcpy(
            np_buffer_ptr,
            buffer_ptr,
            num_samples * async_data.bytes_per_sample,
        )

        # Keep streaming when no callback is installed. Without this default
        # `result` is never assigned, the read below raises UnboundLocalError
        # inside the callback, and the stream stops on its very first buffer
        # with state STREAM_DONE and no error reported to the caller.
        result = 0

        try:
            if global_callbacks[<size_t> dev]['__rx_callback_with_metadata'] is not None:
                result = device.pybladerf_invoke_stream_callback(
                    global_callbacks[<size_t> dev]['__rx_callback_with_metadata'],
                    global_callbacks[<size_t> dev]['device'], pystream, np_buffer,
                    num_samples, _make_rx_callback_metadata(
                        meta[0].timestamp, meta[0].flags, meta[0].status,
                        meta[0].actual_count, meta[0].rx_epoch_id_valid,
                        meta[0].rx_epoch_id, meta[0].rx_clipping_flags,
                        int(pystream.layout), num_samples))
            elif global_callbacks[<size_t> dev]['__rx_callback'] is not None:
                result = device.pybladerf_invoke_stream_callback(
                    global_callbacks[<size_t> dev]['__rx_callback'],
                    global_callbacks[<size_t> dev]['device'], pystream,
                    np_buffer, num_samples)
        except BaseException:
            device.pybladerf_end_rx_data_delivery()
            stream.error_code = PYBLADERF_CALLBACK_ERROR
            return PYBLADERF_STREAM_SHUTDOWN

        if result == 0:
            device.pybladerf_end_rx_data_delivery()
            return pystream.get_next_buffer_ptr()

        device.pybladerf_end_rx_data_delivery()
        return PYBLADERF_STREAM_SHUTDOWN


@cython.boundscheck(False)
@cython.wraparound(False)
cdef void *__rx_callback_SC8_Q7(cbladerf.bladerf *dev, cbladerf.bladerf_stream *stream, cbladerf.bladerf_metadata *meta, void *samples, size_t num_samples, void *user_data) noexcept nogil:
    global global_callbacks
    cdef pybladerf_async_data *async_data = <pybladerf_async_data*> user_data
    cdef uint8_t *buffer_ptr = <uint8_t*> samples
    cdef uint8_t *np_buffer_ptr

    with gil:
        pystream = <pybladerf_stream> async_data.pystream
        device = global_callbacks[<size_t> dev]['device']
        # Fail closed while an earlier RF-event callback is still running.
        try:
            if not device.pybladerf_invoke_stream_callback(
                    device.pybladerf_dispatch_rf_events):
                device.pybladerf_defer_rx_data_delivery()
                return PYBLADERF_STREAM_REUSE_BUFFER
            device.pybladerf_invoke_stream_callback(
                device.pybladerf_dispatch_deferred_rx_data_withheld)
            if device.pybladerf_rx_delivery_revoked():
                device.pybladerf_invoke_stream_callback(
                    device.pybladerf_dispatch_rx_data_withheld)
                return PYBLADERF_STREAM_REUSE_BUFFER
            if num_samples == 0:
                device.pybladerf_invoke_stream_callback(
                    device.pybladerf_dispatch_rx_data_withheld)
                return PYBLADERF_STREAM_REUSE_BUFFER
        except BaseException:
            stream.error_code = PYBLADERF_CALLBACK_ERROR
            return PYBLADERF_STREAM_SHUTDOWN

        try:
            if not device.pybladerf_begin_rx_data_delivery():
                return PYBLADERF_STREAM_REUSE_BUFFER
        except BaseException:
            stream.error_code = PYBLADERF_CALLBACK_ERROR
            return PYBLADERF_STREAM_SHUTDOWN

        try:
            np_buffer = np.empty(num_samples * 2, dtype=np.int8)
        except BaseException:
            device.pybladerf_end_rx_data_delivery()
            stream.error_code = PYBLADERF_CALLBACK_ERROR
            return PYBLADERF_STREAM_SHUTDOWN
        np_buffer_ptr = <uint8_t*> <uintptr_t> np_buffer.ctypes.data

        memcpy(
            np_buffer_ptr,
            buffer_ptr,
            num_samples * async_data.bytes_per_sample,
        )

        # Keep streaming when no callback is installed. Without this default
        # `result` is never assigned, the read below raises UnboundLocalError
        # inside the callback, and the stream stops on its very first buffer
        # with state STREAM_DONE and no error reported to the caller.
        result = 0

        try:
            if global_callbacks[<size_t> dev]['__rx_callback_with_metadata'] is not None:
                result = device.pybladerf_invoke_stream_callback(
                    global_callbacks[<size_t> dev]['__rx_callback_with_metadata'],
                    global_callbacks[<size_t> dev]['device'], pystream, np_buffer,
                    num_samples, _make_rx_callback_metadata(
                        meta[0].timestamp, meta[0].flags, meta[0].status,
                        meta[0].actual_count, meta[0].rx_epoch_id_valid,
                        meta[0].rx_epoch_id, meta[0].rx_clipping_flags,
                        int(pystream.layout), num_samples))
            elif global_callbacks[<size_t> dev]['__rx_callback'] is not None:
                result = device.pybladerf_invoke_stream_callback(
                    global_callbacks[<size_t> dev]['__rx_callback'],
                    global_callbacks[<size_t> dev]['device'], pystream,
                    np_buffer, num_samples)
        except BaseException:
            device.pybladerf_end_rx_data_delivery()
            stream.error_code = PYBLADERF_CALLBACK_ERROR
            return PYBLADERF_STREAM_SHUTDOWN

        if result == 0:
            device.pybladerf_end_rx_data_delivery()
            return pystream.get_next_buffer_ptr()

        device.pybladerf_end_rx_data_delivery()
        return PYBLADERF_STREAM_SHUTDOWN


@cython.boundscheck(False)
@cython.wraparound(False)
cdef void *__tx_callback_SC16_Q11(cbladerf.bladerf *dev, cbladerf.bladerf_stream *stream, cbladerf.bladerf_metadata *meta, void *samples, size_t num_samples, void *user_data) noexcept nogil:
    global global_callbacks
    cdef pybladerf_async_data *async_data = <pybladerf_async_data*> user_data
    cdef uint8_t *np_buffer_ptr
    cdef uint8_t *buffer_ptr
    cdef int valid_length
    cdef int result
    cdef size_t valid_bytes

    if samples != NULL:
        __tx_complete_callback_SC16_Q11(dev, stream, meta, samples, num_samples, user_data)
        if stream.error_code != 0:
            return PYBLADERF_STREAM_SHUTDOWN

    with gil:
        pystream = <pybladerf_stream> async_data.pystream
        buffer_ptr = <uint8_t*> pystream.get_next_buffer_ptr()

        try:
            np_buffer = np.zeros(num_samples * 2, dtype=np.int16)
        except BaseException:
            stream.error_code = PYBLADERF_CALLBACK_ERROR
            return PYBLADERF_STREAM_SHUTDOWN
        np_buffer_ptr = <uint8_t*> <uintptr_t> np_buffer.ctypes.data
        valid_num_samples = c_int(num_samples)
        # No producer means no TX payload. Never branch on an uninitialized
        # C local or submit the zero-filled scratch buffer by accident.
        result = 1  # PYBLADERF_STREAM_NO_DATA

        try:
            if global_callbacks[<size_t> dev]['__tx_callback'] is not None:
                result = global_callbacks[<size_t> dev]['device'].pybladerf_invoke_stream_callback(
                    global_callbacks[<size_t> dev]['__tx_callback'],
                    global_callbacks[<size_t> dev]['device'], pystream,
                    np_buffer, num_samples, valid_num_samples)
        except BaseException:
            stream.error_code = PYBLADERF_CALLBACK_ERROR
            return PYBLADERF_STREAM_SHUTDOWN

        valid_length = valid_num_samples.value

    if result == 0:
        if valid_length < 0 or <size_t>valid_length > num_samples:
            # The callback controls this length; fail closed before it can
            # turn into an out-of-bounds memcpy in either direction.
            stream.error_code = PYBLADERF_CALLBACK_ERROR
            return PYBLADERF_STREAM_SHUTDOWN
        if valid_length == 0:
            return PYBLADERF_STREAM_NO_DATA
        valid_bytes = <size_t>valid_length * async_data.bytes_per_sample
        memset(np_buffer_ptr + valid_bytes, 0,
               (num_samples - <size_t>valid_length) *
               async_data.bytes_per_sample)
        memcpy(
            buffer_ptr,
            np_buffer_ptr,
            num_samples * async_data.bytes_per_sample,
        )
        return <void*> buffer_ptr

    elif result == 1:
        return PYBLADERF_STREAM_NO_DATA

    return PYBLADERF_STREAM_SHUTDOWN


@cython.boundscheck(False)
@cython.wraparound(False)
cdef void *__tx_callback_SC8_Q7(cbladerf.bladerf *dev, cbladerf.bladerf_stream *stream, cbladerf.bladerf_metadata *meta, void *samples, size_t num_samples, void *user_data) noexcept nogil:
    global global_callbacks
    cdef pybladerf_async_data *async_data = <pybladerf_async_data*> user_data
    cdef uint8_t *np_buffer_ptr
    cdef uint8_t *buffer_ptr
    cdef int valid_length
    cdef int result
    cdef size_t valid_bytes

    if samples != NULL:
        __tx_complete_callback_SC8_Q7(dev, stream, meta, samples, num_samples, user_data)
        if stream.error_code != 0:
            return PYBLADERF_STREAM_SHUTDOWN

    with gil:
        pystream = <pybladerf_stream> async_data.pystream
        buffer_ptr = <uint8_t*> pystream.get_next_buffer_ptr()

        buffer_size = num_samples * 2
        try:
            np_buffer = np.zeros(buffer_size, dtype=np.int8)
        except BaseException:
            stream.error_code = PYBLADERF_CALLBACK_ERROR
            return PYBLADERF_STREAM_SHUTDOWN
        np_buffer_ptr = <uint8_t*> <uintptr_t> np_buffer.ctypes.data
        valid_num_samples = c_int(num_samples)
        # Match SC16: an absent producer must not expose an uninitialized
        # callback result as a valid transmit buffer.
        result = 1  # PYBLADERF_STREAM_NO_DATA

        try:
            if global_callbacks[<size_t> dev]['__tx_callback'] is not None:
                result = global_callbacks[<size_t> dev]['device'].pybladerf_invoke_stream_callback(
                    global_callbacks[<size_t> dev]['__tx_callback'],
                    global_callbacks[<size_t> dev]['device'], pystream,
                    np_buffer, num_samples, valid_num_samples)
        except BaseException:
            stream.error_code = PYBLADERF_CALLBACK_ERROR
            return PYBLADERF_STREAM_SHUTDOWN

        valid_length = valid_num_samples.value

    if result == 0:
        if valid_length < 0 or <size_t>valid_length > num_samples:
            stream.error_code = PYBLADERF_CALLBACK_ERROR
            return PYBLADERF_STREAM_SHUTDOWN
        if valid_length == 0:
            return PYBLADERF_STREAM_NO_DATA
        valid_bytes = <size_t>valid_length * async_data.bytes_per_sample
        memset(np_buffer_ptr + valid_bytes, 0,
               (num_samples - <size_t>valid_length) *
               async_data.bytes_per_sample)
        memcpy(
            buffer_ptr,
            np_buffer_ptr,
            num_samples * async_data.bytes_per_sample,
        )
        return <void*> buffer_ptr

    elif result == 1:
        return PYBLADERF_STREAM_NO_DATA

    return PYBLADERF_STREAM_SHUTDOWN


@cython.boundscheck(False)
@cython.wraparound(False)
cdef void __tx_complete_callback_SC16_Q11(cbladerf.bladerf *dev, cbladerf.bladerf_stream *stream, cbladerf.bladerf_metadata *meta, void *samples, size_t num_samples, void *user_data) noexcept nogil:
    global global_callbacks
    cdef pybladerf_async_data *async_data = <pybladerf_async_data*> user_data
    cdef uint8_t *buffer_ptr = <uint8_t*> samples
    cdef uint8_t *np_buffer_ptr

    with gil:
        pystream = <pybladerf_stream> async_data.pystream

        try:
            np_buffer = np.empty(num_samples * 2, dtype=np.int16)
        except BaseException:
            stream.error_code = PYBLADERF_CALLBACK_ERROR
            return
        np_buffer_ptr = <uint8_t*> <uintptr_t> np_buffer.ctypes.data

        memcpy(
            np_buffer_ptr,
            buffer_ptr,
            num_samples * async_data.bytes_per_sample,
        )

        try:
            if global_callbacks[<size_t> dev]['__tx_complete_callback'] is not None and global_callbacks[<size_t> dev]['tx_complete_enabled']:
                global_callbacks[<size_t> dev]['device'].pybladerf_invoke_stream_callback(
                    global_callbacks[<size_t> dev]['__tx_complete_callback'],
                    global_callbacks[<size_t> dev]['device'], pystream,
                    np_buffer, num_samples)
        except BaseException:
            stream.error_code = PYBLADERF_CALLBACK_ERROR


@cython.boundscheck(False)
@cython.wraparound(False)
cdef void __tx_complete_callback_SC8_Q7(cbladerf.bladerf *dev, cbladerf.bladerf_stream *stream, cbladerf.bladerf_metadata *meta, void *samples, size_t num_samples, void *user_data) noexcept nogil:
    global global_callbacks
    cdef pybladerf_async_data *async_data = <pybladerf_async_data*> user_data
    cdef uint8_t *buffer_ptr = <uint8_t*> samples
    cdef uint8_t *np_buffer_ptr

    with gil:
        pystream = <pybladerf_stream> async_data.pystream

        try:
            np_buffer = np.empty(num_samples * 2, dtype=np.int8)
        except BaseException:
            stream.error_code = PYBLADERF_CALLBACK_ERROR
            return
        np_buffer_ptr = <uint8_t*> <uintptr_t> np_buffer.ctypes.data

        memcpy(
            np_buffer_ptr,
            buffer_ptr,
            num_samples * async_data.bytes_per_sample,
        )

        try:
            if global_callbacks[<size_t> dev]['__tx_complete_callback'] is not None and global_callbacks[<size_t> dev]['tx_complete_enabled']:
                global_callbacks[<size_t> dev]['device'].pybladerf_invoke_stream_callback(
                    global_callbacks[<size_t> dev]['__tx_complete_callback'],
                    global_callbacks[<size_t> dev]['device'], pystream,
                    np_buffer, num_samples)
        except BaseException:
            stream.error_code = PYBLADERF_CALLBACK_ERROR


cdef dict _rx_spatial_fir_status_dict(cbladerf.bladerf_rx_spatial_fir_status *st):
    return {
        'host_generation': st.host_generation,
        'fpga_tag': st.fpga_tag,
        'bypass_active': bool(st.bypass_active),
        'identity': bool(st.identity),
        'both_lanes': bool(st.both_lanes),
        'sat_rx1': bool(st.sat_rx1),
        'sat_rx2': bool(st.sat_rx2),
        'rx_epoch_id': st.rx_epoch_id,
        'rx_transaction_id': st.rx_transaction_id,
    }


cdef class PyBladerfDevice:

    def __cinit__(self):
        self.__bladerf_device = NULL
        # Last sync_config() per direction (0 = RX, 1 = TX) and which
        # directions libbladeRF has torn down via enable_module(False).
        self.__sync_config = {}
        self.__sync_torn_down = set()
        self.__auto_reconfig = True
        self.__rf_event_callbacks = []
        self.__rf_event_callback_errors = _RFEventCallbackErrors()
        self.__async_streams = []
        self.__stream_creations_active = 0
        self.__rf_event_cursor = 0
        self.__rf_event_dispatching = False
        self.__rf_event_dispatch_pending = False
        self.__rx_data_withheld = False
        self.__rx_delivery_revoked = False
        self.__rx_delivery_revoked_reason = None
        self.__rx_delivery_epoch = None
        self.__rx_dispatch_rejected_iq = False
        self.__rx_event_dispatch_deferred = False
        self.__rf_event_dispatch_lock = threading.RLock()
        self.__rf_event_lifecycle_lock = threading.RLock()
        self.__rf_event_dispatch_thread_id = None
        self.__rx_data_delivery_thread_id = None
        self.__rf_event_closing = False
        self.__rf_event_poll_stop = None
        self.__rf_event_poll_thread = None
        self.__stream_callback_thread_ids = set()

    def __dealloc__(self):
        global global_callbacks

        if self.__bladerf_device != NULL:
            if <size_t> self.__bladerf_device in global_callbacks.keys():
                global_callbacks.pop(<size_t> self.__bladerf_device)

            with nogil:
                cbladerf.bladerf_close(self.__bladerf_device)
            self.__bladerf_device = NULL

    def _begin_async_stream_creation(self) -> None:
        with self.__rf_event_lifecycle_lock:
            if self.__rf_event_closing or self.__bladerf_device is NULL:
                raise RuntimeError('cannot create stream on a closing device')
            self.__stream_creations_active += 1

    def _finish_async_stream_creation(self, stream=None) -> None:
        with self.__rf_event_lifecycle_lock:
            try:
                if stream is not None:
                    self.__async_streams.append(stream)
            finally:
                if self.__stream_creations_active > 0:
                    self.__stream_creations_active -= 1

    # ---- inner functions ---- #
    cdef cbladerf.bladerf *get_ptr(self):
        return self.__bladerf_device

    cdef cbladerf.bladerf **get_double_ptr(self):
        return &self.__bladerf_device

    cdef void _setup_device(self):
        global global_callbacks

        if self.__bladerf_device is not NULL:
            self.serialno = self.pybladerf_get_serial()

            global_callbacks[<size_t> self.__bladerf_device] = {
                '__rx_callback': None,
                '__rx_callback_with_metadata': None,
                '__tx_callback': None,
                '__tx_complete_callback': None,
                'tx_complete_enabled': False,
                'device': self,
            }
            return

        raise RuntimeError(f'_setup_device() failed: Device not initialized!')

    # ---- device ---- #
    def pybladerf_close(self) -> None:
        global global_callbacks

        _reject_stream_callback_close(
            self.__stream_callback_thread_ids, threading.get_ident())

        # A callback runs on the poller thread while the dispatcher owns its
        # lock. Closing there would destroy the native handle underneath the
        # active dispatch and bypass the normal poller join.
        _reject_rf_event_poller_close(
            self.__rf_event_poll_thread, threading.current_thread())
        _reject_rf_event_callback_close(
            self.__rf_event_dispatch_thread_id, threading.get_ident())

        # Serialize close against callback registration. Otherwise add() can
        # observe a live poller just before close stops it, leaving a callback
        # registered with no thread left to deliver events.
        with self.__rf_event_lifecycle_lock:
            _require_no_async_streams(
                len(self.__async_streams), self.__stream_creations_active)
            self.__rf_event_closing = True
            stop_event = self.__rf_event_poll_stop
            poller = self.__rf_event_poll_thread
            if stop_event is not None:
                stop_event.set()
        if poller is not None:
            poller.join()

        # A sync/API call may be dispatching RF events from a thread other
        # than the poller. Keep the native handle alive until that dispatch
        # has left bladerf_rf_events_since(). The poller is already joined,
        # and __rf_event_closing prevents a new observer from starting.
        with self.__rf_event_dispatch_lock:
            with self.__rf_event_lifecycle_lock:
                self.__rf_event_poll_stop = None
                self.__rf_event_poll_thread = None
                if self.__bladerf_device is not NULL:
                    if <size_t> self.__bladerf_device in global_callbacks.keys():
                        global_callbacks.pop(<size_t> self.__bladerf_device)

                    with nogil:
                        cbladerf.bladerf_close(self.__bladerf_device)
                    self.__bladerf_device = NULL
                self.__rf_event_callbacks.clear()

    def pybladerf_invoke_stream_callback(self, callback, *args):
        """Track native callback context so forbidden teardown fails clearly."""
        thread_id = threading.get_ident()
        was_active = thread_id in self.__stream_callback_thread_ids
        self.__stream_callback_thread_ids.add(thread_id)
        try:
            return callback(*args)
        finally:
            if not was_active:
                self.__stream_callback_thread_ids.discard(thread_id)

    def pybladerf_get_devinfo(self) -> pybladerf_devinfo:
        cdef int _ng_rc
        cdef cbladerf.bladerf_devinfo * _ng_a1
        cdef pybladerf_devinfo info = pybladerf_devinfo()
        _ng_a1 = info.get_ptr()
        with nogil:
            _ng_rc = cbladerf.bladerf_get_devinfo(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        raise_error('pybladerf_get_devinfo()', result)
        return info

    cdef cbladerf.bladerf_backendinfo pybladerf_get_backendinfo(self):
        cdef int _ng_rc
        cdef cbladerf.bladerf_backendinfo info
        with nogil:
            _ng_rc = cbladerf.bladerf_get_backendinfo(self.__bladerf_device, &info)
        result = _ng_rc
        raise_error('pybladerf_get_backendinfo()', result)
        return info

    def pybladerf_get_serial(self) -> str:
        cdef int _ng_rc
        cdef cbladerf.bladerf_serial serial
        with nogil:
            _ng_rc = cbladerf.bladerf_get_serial_struct(self.__bladerf_device, &serial)
        result = _ng_rc
        raise_error('pybladerf_get_serial_struct()', result)
        return serial.serial.decode('utf-8')

    def pybladerf_get_fpga_size(self) -> pybladerf_fpga_size:
        cdef int _ng_rc
        cdef cbladerf.bladerf_fpga_size size
        with nogil:
            _ng_rc = cbladerf.bladerf_get_fpga_size(self.__bladerf_device, &size)
        result = _ng_rc
        raise_error('pybladerf_get_fpga_size()', result)
        return pybladerf_fpga_size(size)

    def pybladerf_get_fpga_bytes(self) -> int:
        cdef int _ng_rc
        cdef size_t size
        with nogil:
            _ng_rc = cbladerf.bladerf_get_fpga_bytes(self.__bladerf_device, &size)
        result = _ng_rc
        raise_error('pybladerf_get_fpga_bytes()', result)
        return size

    def pybladerf_get_flash_size(self) -> tuple[int, bool]:
        cdef int _ng_rc
        cdef uint32_t size
        cdef c_bool is_guess
        with nogil:
            _ng_rc = cbladerf.bladerf_get_flash_size(self.__bladerf_device, &size, &is_guess)
        result = _ng_rc
        raise_error('pybladerf_get_flash_size()', result)
        return size, is_guess

    def pybladerf_fw_version(self) -> pybladerf_version:
        cdef int _ng_rc
        cdef cbladerf.bladerf_version * _ng_a1
        cdef pybladerf_version version = pybladerf_version()
        _ng_a1 = version.get_ptr()
        with nogil:
            _ng_rc = cbladerf.bladerf_fw_version(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        raise_error('pybladerf_fw_version()', result)
        return version

    def pybladerf_is_fpga_configured(self) -> bool:
        cdef int _ng_rc
        with nogil:
            _ng_rc = cbladerf.bladerf_is_fpga_configured(self.__bladerf_device)
        result = _ng_rc
        raise_error('pybladerf_is_fpga_configured()', result)
        return result

    def pybladerf_fpga_version(self) -> pybladerf_version:
        cdef int _ng_rc
        cdef cbladerf.bladerf_version * _ng_a1
        cdef pybladerf_version version = pybladerf_version()
        _ng_a1 = version.get_ptr()
        with nogil:
            _ng_rc = cbladerf.bladerf_fpga_version(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        raise_error('pybladerf_fpga_version()', result)
        return version

    def pybladerf_get_fpga_source(self) -> pybladerf_fpga_source:
        cdef int _ng_rc
        cdef cbladerf.bladerf_fpga_source source
        with nogil:
            _ng_rc = cbladerf.bladerf_get_fpga_source(self.__bladerf_device, &source)
        result = _ng_rc
        raise_error('pybladerf_get_fpga_source()', result)
        return pybladerf_fpga_source(source)

    def pybladerf_device_speed(self) -> pybladerf_dev_speed:
        cdef cbladerf.bladerf_dev_speed _ng_speed
        with nogil:
            _ng_speed = cbladerf.bladerf_device_speed(self.__bladerf_device)
        return pybladerf_dev_speed(_ng_speed)

    def pybladerf_get_board_name(self) -> str:
        return cbladerf.bladerf_get_board_name(self.__bladerf_device).decode('utf-8')

    def pybladerf_get_channel_count(self, direction) -> int:
        direction = _reject_boolean_enum(direction, 'direction')
        return cbladerf.bladerf_get_channel_count(self.__bladerf_device, direction)

    def pybladerf_set_gain(self, channel, gain) -> None:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef int _ng_a2
        channel = _validate_channel(channel)
        _ng_a1 = channel
        _ng_a2 = gain
        with nogil:
            _ng_rc = cbladerf.bladerf_set_gain(self.__bladerf_device, _ng_a1, _ng_a2)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_gain()', result)

    def pybladerf_add_rf_event_callback(self, callback) -> None:
        """Register an observer for all RF events, including RX/TX
        validity, TX RFIC state, scheduled TX LO pending/applied/lost events,
        stream faults, and incomplete-history notifications. TX frequency
        validity is reported separately from transport and RFIC certificates.
        A TX retune revokes the aggregate, RFIC-state, and frequency
        certificates; the wrapper restores aggregate validity only after a
        later native status-recovery event verifies transport and RFIC state.

        Native history is polled on a daemon thread, so runtime events are
        delivered while another call such as ``sync_rx`` is blocked. Callback
        code can therefore run on this poller thread as well as on the thread
        that completes a wrapper API call or the async RX backend thread. RX
        callbacks run without libbladeRF's stream mutex, but still execute on
        the streaming thread: keep observers short, and do not deinitialize
        the active stream or close its device from the callback. The wrapper
        rejects stream deinit and device close from async stream callbacks,
        and both operations from RF event callbacks. Request stream shutdown
        via its callback return value and tear it down after the callback returns.
        """
        if not callable(callback):
            raise TypeError('callback must be callable')
        # Use the same dispatch→lifecycle lock order as close(). A callback
        # may register another observer reentrantly while dispatch owns its
        # RLock; lifecycle→dispatch here could deadlock against that callback
        # if another thread had already entered registration.
        with self.__rf_event_dispatch_lock:
            with self.__rf_event_lifecycle_lock:
                if self.__rf_event_closing:
                    raise RuntimeError(
                        'cannot register callback on a closed device')
                # Start at the current tail so registration never replays old events.
                if not self.__rf_event_callbacks:
                    # Native libbladeRF remains the admission authority while
                    # there is no Python observer. Start a new observer fence
                    # here; an incomplete retained tail below will immediately
                    # revoke it again.
                    self.__rx_delivery_revoked = False
                tail = self.pybladerf_rf_events_since(self.__rf_event_cursor)
                self.__rf_event_cursor = _rf_event_registration_cursor(
                    self.__rf_event_cursor, tail)
                self.__rf_event_callbacks.append(callback)
                if self.__rf_event_poll_thread is None:
                    stop_event = threading.Event()
                    poller = threading.Thread(
                        target=_rf_event_poll_loop,
                        args=(stop_event, weakref.ref(self), 0.02),
                        name='bladeRF-rf-events',
                        daemon=True,
                    )
                    self.__rf_event_poll_stop = stop_event
                    self.__rf_event_poll_thread = poller

                    def poller_start_failed(exc):
                        # Undo this registration before notifying existing
                        # observers. A reentrant callback may register again;
                        # it must see no half-started poller or stale observer.
                        self.__rf_event_poll_stop = None
                        self.__rf_event_poll_thread = None
                        _remove_last_rf_event_callback(
                            self.__rf_event_callbacks, callback)
                        self._record_rf_event_poller_error(exc)

                    try:
                        _start_rf_event_poller(
                            poller, poller_start_failed)
                    except RuntimeError:
                        # Thread creation is part of the event-delivery
                        # contract; the failure handler has rolled back the
                        # registration and closed the RX delivery fence.
                        raise

    def pybladerf_remove_rf_event_callback(self, callback) -> None:
        with self.__rf_event_dispatch_lock:
            self.__rf_event_callbacks.remove(callback)

    def pybladerf_get_rf_event_callback_errors(self, clear: bool = False) -> list:
        # Callback and poller failures are appended while holding this lock.
        # Snapshot and clear atomically so a concurrent failure cannot be
        # erased after it was omitted from the returned diagnostic batch.
        with self.__rf_event_dispatch_lock:
            errors = list(self.__rf_event_callback_errors)
            if clear:
                self.__rf_event_callback_errors.clear()
            return errors

    def _record_rf_event_poller_error(self, exc) -> None:
        with self.__rf_event_dispatch_lock:
            callbacks = tuple(self.__rf_event_callbacks)
            self.__rx_delivery_epoch = None
            self.__rx_delivery_revoked, notification = \
                _make_rf_event_poller_failure(
                    self.__rx_delivery_revoked, exc,
                    self.__rf_event_callback_errors)
            self.__rx_dispatch_rejected_iq = True
            self.__rf_event_dispatching = True
            self.__rf_event_dispatch_thread_id = threading.get_ident()
            try:
                _deliver_rf_event(callbacks, self.__rf_event_callback_errors,
                                  notification)
            finally:
                self.__rf_event_dispatch_thread_id = None
                self.__rf_event_dispatching = False

    def pybladerf_rf_events_since(self, after_sequence=None) -> dict:
        cdef int _ng_rc
        cdef cbladerf.bladerf_rf_event events[64]
        cdef uint32_t count = 0
        cdef uint64_t next_sequence = 0
        cdef cbladerf.c_bool complete = False
        cdef int result
        cdef list items = []
        cdef uint64_t cursor = self.__rf_event_cursor if after_sequence is None else after_sequence
        cdef cbladerf.bladerf_rf_event *event
        with nogil:
            _ng_rc = cbladerf.bladerf_rf_events_get_since(self.__bladerf_device, cursor, events, 64, &count, &next_sequence, &complete)
        result = _ng_rc
        if result != 0 and complete:
            raise_error('pybladerf_rf_events_since()', result)
        for i in range(count):
            event = &events[i]
            items.append({
                'host_monotonic_ns': event.host_monotonic_ns,
                'fpga_timestamp': event.fpga_timestamp,
                'transaction_id': event.transaction_id,
                'epoch_id': event.epoch_id,
                'requested_rx_lo_hz': event.requested_rx_lo_hz,
                'readback_rx_lo_hz': event.readback_rx_lo_hz,
                **_rf_event_frequency_fields(
                    event.event_type, event.requested_rx_lo_hz,
                    event.readback_rx_lo_hz),
                'rfic_status': event.rfic_status,
                'nios_failure_stage': _rf_event_nios_failure_stage(
                    event.event_type, event.flags, event.rfic_status),
                'fpga_state': int(event.fpga_state),
                'event_type': int(event.event_type),
                'event_name': _rf_event_name(event.event_type),
                'flags': event.flags,
                'invalidation_reason': _rf_invalidation_reason(
                    event.event_type, event.flags),
                'error_code': event.error_code,
                **_rf_event_validity_fields(event.event_type, event.flags,
                                            event.rfic_status,
                                            event.epoch_id),
            })
        if not complete:
            _mark_rf_event_validity_untrusted(items)
        if result == cbladerf.BLADERF_ERR_MEM:
            incomplete_reason = 'page_capacity'
        elif result != 0:
            incomplete_reason = 'invalid_cursor'
        else:
            incomplete_reason = 'history_overrun'
        _correlate_rx_invalidation_channel(items)
        return {'events': items, 'next_sequence': next_sequence,
                'history_complete': bool(complete),
                'incomplete_reason': (incomplete_reason if not complete
                                      else None)}

    def pybladerf_dispatch_rf_events(self,
                                     capture_close: bool = False,
                                     wait: bool = False) -> bool:
        """Deliver pending native RF events to subscribers.

        Returns False when this call could not establish that every event up
        to now was delivered without callback failure. ``wait=True`` blocks
        behind a batch another thread is delivering and then drains the rest
        itself; use it only from a thread that holds no lock taken by an RF
        event callback. Re-entry from a callback never waits.
        """
        # Do not consume the library's event history merely because an API
        # call completed. Without a subscriber, callers must still be able to
        # retrieve those events later with pybladerf_rf_events_since(); the
        # bounded C ring is the unconditional notification channel.
        if not self.__rf_event_callbacks:
            self.__rx_dispatch_rejected_iq = False
            return True
        # A setter called from an IQ callback may append invalidation while
        # that callback is still consuming the admitted block. Deliver it
        # after the block callback returns, preserving callback order even
        # though the dispatch lock is recursive for ordinary wrapper calls.
        if self.__rx_data_delivery_thread_id == threading.get_ident():
            return False
        # The RLock permits callbacks to use wrapper methods that may drain
        # events. Suppress that recursive drain so a newly appended event
        # cannot overtake the remainder of the current batch.
        may_dispatch, pending = _rf_event_dispatch_request(
            self.__rf_event_dispatching and
            self.__rf_event_dispatch_thread_id == threading.get_ident())
        if not may_dispatch:
            self.__rf_event_dispatch_pending = pending
            return False
        # Without ``wait`` a completion dispatch does not queue behind another
        # thread's batch: its caller may hold a lock that the running
        # callback is waiting for (a delivery commit that re-drains under
        # its own validity lock). The poller drains what is left behind.
        if not _acquire_rf_event_dispatch(self.__rf_event_dispatch_lock,
                                          wait):
            return False
        self.__rf_event_dispatch_pending = pending
        self.__rf_event_dispatching = True
        self.__rf_event_dispatch_thread_id = threading.get_ident()
        callback_errors_before = self.__rf_event_callback_errors.generation
        try:
            previous_cursor = self.__rf_event_cursor
            result = self.pybladerf_rf_events_since()
            self.__rf_event_cursor = result['next_sequence']
            self.__rx_delivery_epoch = _annotate_stale_rx_events(
                result['events'], self.__rx_delivery_epoch,
                bool(result['history_complete']))
            if any(event['event_name'] == 'rx_data_withheld'
                   for event in result['events']):
                # The native event is richer and durable; do not also synthesize
                # the generic event-only callback notice for the same withheld run.
                self.__rx_data_withheld = True
            notifications = _dispatch_rf_event_batch(
                self.__rf_event_callbacks,
                self.__rf_event_callback_errors, result, previous_cursor)
            current_delivery_revoked = _rx_delivery_revoked_after_events(
                self.__rx_delivery_revoked,
                ([event for event in notifications
                  if event.get('event_name') != 'rx_capture_closed']
                 if capture_close else notifications))
            revocation_reason = _last_rx_revocation_reason(notifications)
            if revocation_reason is not None:
                self.__rx_delivery_revoked_reason = revocation_reason
            self.__rx_delivery_revoked = _rx_delivery_revoked_after_events(
                self.__rx_delivery_revoked, notifications)
            if self.__rf_event_callback_errors.generation != callback_errors_before:
                # A subscriber may be the layer that enforces RX validity.
                # If it missed any part of this batch, keep IQ fenced until a
                # later, complete host-data event re-establishes delivery.
                self.__rx_delivery_revoked = True
                self.__rx_delivery_revoked_reason = (
                    "rf_event_callback_error")
                current_delivery_revoked = True
            self.__rx_dispatch_rejected_iq = current_delivery_revoked
        finally:
            self.__rf_event_dispatch_thread_id = None
            self.__rf_event_dispatching = False
            self.__rf_event_dispatch_lock.release()
        return (self.__rf_event_callback_errors.generation == callback_errors_before and
                not self.__rf_event_dispatch_pending)

    def pybladerf_rx_delivery_revoked_reason(self):
        """Event (and field) that last closed the RX delivery fence."""
        return self.__rx_delivery_revoked_reason

    def pybladerf_rx_delivery_revoked(self) -> bool:
        return bool(self.__rf_event_callbacks and
                    self.__rx_delivery_revoked)

    def pybladerf_rx_dispatch_rejected_iq(self) -> bool:
        return bool(self.__rx_dispatch_rejected_iq)

    def pybladerf_defer_rx_data_delivery(self) -> None:
        self.__rx_event_dispatch_deferred = True

    def pybladerf_dispatch_deferred_rx_data_withheld(self) -> None:
        if self.__rx_event_dispatch_deferred:
            self.__rx_event_dispatch_deferred = False
            self.pybladerf_dispatch_rx_data_withheld()

    def pybladerf_dispatch_rx_data_withheld(self) -> None:
        self.__rx_data_withheld = _dispatch_rx_data_withheld(
            self.__rf_event_callbacks, self.__rf_event_callback_errors,
            self.__rx_data_withheld)

    def pybladerf_mark_rx_data_delivered(self) -> None:
        self.__rx_data_withheld = False

    def pybladerf_begin_rx_data_delivery(self) -> bool:
        """Lock event dispatch across final validity check and IQ callback."""
        admitted = _begin_rx_data_delivery(
            self.__rf_event_dispatch_lock,
            self.pybladerf_dispatch_rf_events,
            self.pybladerf_defer_rx_data_delivery,
            self.pybladerf_dispatch_deferred_rx_data_withheld,
            self.pybladerf_rx_delivery_revoked,
            self.pybladerf_dispatch_rx_data_withheld)
        if admitted:
            self.__rx_data_delivery_thread_id = threading.get_ident()
            self.pybladerf_mark_rx_data_delivered()
        return admitted

    def pybladerf_end_rx_data_delivery(self) -> None:
        self.__rx_data_delivery_thread_id = None
        self.__rf_event_dispatch_lock.release()

    def pybladerf_get_gain(self, channel) -> int:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef int gain
        channel = _validate_channel(channel)
        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_get_gain(self.__bladerf_device, _ng_a1, &gain)
        result = _ng_rc
        raise_error('pybladerf_get_gain()', result)
        return gain

    def pybladerf_get_rfic_register(self, address) -> int:
        """Read one AD9361 register for RF state diagnosis."""
        cdef int _ng_rc
        cdef uint16_t _ng_a1
        cdef uint8_t val
        address = self.__validate_uint16(address, 'address')
        if address > 0x3FF:
            raise ValueError('address must fit the AD9361 10-bit register map')
        _ng_a1 = address
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rfic_register(self.__bladerf_device, _ng_a1, &val)
        result = _ng_rc
        raise_error('pybladerf_get_rfic_register()', result)
        return val

    def pybladerf_rx_transition_begin(self, channel, frequency_hz,
                                      required_events_mask, timeout_ms,
                                      require_rx_data_valid: bool = True,
                                      quick_tune=None) -> int:
        """ADR-0207: event-driven RX retune. Без quick_tune виконує
        host-mode `bladerf_set_frequency`; з quick_tune використовує
        NIOS fastlock recall. В обох випадках FPGA epoch fence
        встановлюється до перебудови. Повертає `transaction_id` для
        `pybladerf_rx_transition_wait()` -- НЕ блокує сам по собі.
        `required_events_mask` складається з OR публічних RF_REQUIRE_* бітів;
        для валідного FPGA epoch використовуйте RF_REQUIRE_EPOCH_VALID.
        `timeout_ms=0` чекає required-подій без обмеження часу.
        RF_REQUIRE_FIRST_HOST_DATA додатково чекає перший META transfer,
        перевірений за epoch і timestamp; якщо він не встигає до timeout,
        пізній перший transfer буде withheld. RF_REQUIRE_RX_X2_HOST_DATA
        вимагає RX_X2 stream і не дозволяє RX_X1 sync/async конфігурацію;
        waiter завершується тільки після першого валідованого RX_X2 META."""
        cdef int _ng_rc
        cdef int _ng_a1
        cdef int _ng_a2
        cdef cbladerf.bladerf_rx_transition_request request
        cdef uint32_t transaction_id
        cdef cbladerf.bladerf_quick_tune *quick_tune_ptr = NULL

        channel = _validate_rx_channel(channel)
        frequency_hz = self.__validate_uint64(frequency_hz, 'frequency_hz', True)
        required_events_mask = self.__validate_uint32(
            required_events_mask, 'required_events_mask')
        timeout_ms = self.__validate_uint32(timeout_ms, 'timeout_ms')
        request.target_frequency_hz = frequency_hz
        request.required_events_mask = required_events_mask
        request.timeout_ms = timeout_ms
        request.require_rx_data_valid = require_rx_data_valid
        request.epoch_settle_samples = 0

        if quick_tune is not None:
            if not isinstance(quick_tune, pybladerf_quick_tune):
                raise TypeError("quick_tune must be pybladerf_quick_tune or None")
            quick_tune_ptr = (<pybladerf_quick_tune>quick_tune).get_ptr()
            _ng_a1 = channel
            with nogil:
                _ng_rc = cbladerf.bladerf_rx_transition_begin_quick_tune(self.__bladerf_device, _ng_a1, &request, quick_tune_ptr, &transaction_id)
            result = _ng_rc
        else:
            _ng_a2 = channel
            with nogil:
                _ng_rc = cbladerf.bladerf_rx_transition_begin(self.__bladerf_device, _ng_a2, &request, &transaction_id)
            result = _ng_rc

        # begin can append CONFIG_ACCEPTED and terminal failure events before
        # returning an error (for example, an FPGA epoch ARM failure). Drain
        # them before raise_error so Python subscribers see the failure on
        # the same call that caused it.
        # begin is asynchronous and its transaction ID is the recovery handle
        # if another dispatcher currently owns callback delivery. Keep that
        # ID available; the durable native ring and poller will deliver the
        # event, while sync_rx still refuses IQ until its own drain succeeds.
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_rx_transition_begin()', result)
        return transaction_id

    def pybladerf_rx_capture_close(self, channel) -> None:
        """Revoke the certified finite-capture epoch and close the FPGA RX gate."""
        cdef int _ng_rc
        cdef int _ng_a1
        channel = _validate_rx_channel(channel)
        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_rx_capture_close(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_rx_capture_close()', result)

    def pybladerf_sync_rx_capture_close(
            self, channel: int, samples: np.ndarray[Any, Any],
            num_samples: int, metadata: pybladerf_metadata,
            timeout_ms: int = 0) -> None:
        """Read one finite RX block and close its certified epoch immediately.

        Keep the sync-read/capture-close boundary inside Cython so Python
        callbacks, conversion, and DSP cannot run while the finite epoch is
        still admitting samples into the RX transport.
        """
        cdef cbladerf.bladerf_metadata *c_metadata_ptr = NULL
        cdef pybladerf_metadata metadata_link
        cdef unsigned int c_num_samples
        cdef unsigned int c_timeout_ms
        cdef int c_channel
        cdef void *c_samples_ptr
        cdef int rx_result
        cdef int close_result = 0
        cdef unsigned int callback_errors_before

        if not isinstance(metadata, pybladerf_metadata):
            raise TypeError('metadata must be pybladerf_metadata')
        self.__validate_sync_sample_buffer(
            samples, num_samples, timeout_ms, 0,
            'pybladerf_sync_rx_capture_close')
        channel = _validate_rx_channel(channel)
        callback_errors_before = self.__rf_event_callback_errors.generation
        c_num_samples = <unsigned int> num_samples
        c_timeout_ms = <unsigned int> timeout_ms
        c_channel = channel
        c_samples_ptr = <void*> <uintptr_t> samples.ctypes.data
        metadata_link = metadata
        c_metadata_ptr = <cbladerf.bladerf_metadata*> metadata_link.get_ptr()

        with nogil:
            rx_result = cbladerf.bladerf_sync_rx(
                self.__bladerf_device, c_samples_ptr, c_num_samples,
                c_metadata_ptr, c_timeout_ms)
            # WOULD_BLOCK is the one retryable outcome: callers may retry the
            # same finite epoch while waiting for its first current-epoch IQ.
            # Every terminal read result must revoke host admission and close
            # the FPGA gate before control returns to Python.
            if rx_result != cbladerf.BLADERF_ERR_WOULD_BLOCK:
                close_result = cbladerf.bladerf_rx_capture_close(
                    self.__bladerf_device, c_channel)
        if rx_result != 0 or close_result != 0:
            # A failed read/close is not an IQ delivery result. Native RX may
            # have copied a valid prefix before its terminal status; do not
            # leave that prefix (or stale caller data) available to Python
            # code that catches the exception and reuses the array.
            samples[:2 * num_samples].fill(0)
        try:
            # The background poller may already be dispatching the close
            # event. A finite capture is allowed to finish in that case:
            # RX_X2 callers validate the native event history atomically at
            # their delivery boundary. The persistent RX delivery fence is
            # expected to be revoked by rx_capture_closed and cannot be used
            # to decide whether this just-read block was valid.
            self.pybladerf_dispatch_rf_events(capture_close=True)
        except BaseException:
            if rx_result == 0:
                samples.fill(0)
            raise
        if rx_result < 0 and close_result < 0:
            raise_error(
                'pybladerf_sync_rx_capture_close() RX failed and capture '
                f'close also failed ({close_result})', rx_result)
        if close_result < 0:
            raise_error('pybladerf_sync_rx_capture_close() close', close_result)
        if (rx_result == 0 and
                self.__rf_event_callback_errors.generation !=
                callback_errors_before):
            samples.fill(0)
            raise_error(
                'pybladerf_sync_rx_capture_close() RF event callback failed',
                cbladerf.BLADERF_ERR_UNEXPECTED)
        raise_error('pybladerf_sync_rx_capture_close() RX', rx_result)

    def pybladerf_rx_transition_wait(self, transaction_id,
                                     timeout_ms) -> dict:
        """Блокує до підтвердження required-подій чи помилки.
        `timeout_ms=0` чекає без обмеження часу.
        `BLADERF_ERR_TIMEOUT` -- явний провал (`RF_STATE_TIMEOUT`),
        НІКОЛИ не трактувати як "ймовірно валідні дані" (ADR §Заборонений
        wait). Повертає останню подію як dict (host_monotonic_ns,
        fpga_state, event_type, error_code, etc)."""
        cdef int _ng_rc
        cdef uint32_t _ng_a1
        cdef uint32_t _ng_a2
        cdef cbladerf.bladerf_rf_event final_event
        cdef unsigned int callback_errors_before

        transaction_id = self.__validate_uint32(
            transaction_id, 'transaction_id', True)
        timeout_ms = self.__validate_uint32(timeout_ms, 'timeout_ms')
        callback_errors_before = self.__rf_event_callback_errors.generation
        _ng_a1 = transaction_id
        _ng_a2 = timeout_ms
        with nogil:
            _ng_rc = cbladerf.bladerf_rx_transition_wait(self.__bladerf_device, _ng_a1, &final_event, _ng_a2)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        if result == 0 and _rf_event_completion_failed(
                callback_errors_before,
                self.__rf_event_callback_errors.generation):
            raise_error(
                'pybladerf_rx_transition_wait() RF event callback failed',
                cbladerf.BLADERF_ERR_UNEXPECTED)
        raise_error('pybladerf_rx_transition_wait()', result)

        return {
            'host_monotonic_ns': final_event.host_monotonic_ns,
            'fpga_timestamp': final_event.fpga_timestamp,
            'transaction_id': final_event.transaction_id,
            'epoch_id': final_event.epoch_id,
            'requested_rx_lo_hz': final_event.requested_rx_lo_hz,
            'readback_rx_lo_hz': final_event.readback_rx_lo_hz,
            **_rf_event_frequency_fields(
                final_event.event_type, final_event.requested_rx_lo_hz,
                final_event.readback_rx_lo_hz),
            'rfic_status': final_event.rfic_status,
            'nios_failure_stage': _rf_event_nios_failure_stage(
                final_event.event_type, final_event.flags,
                final_event.rfic_status),
            'fpga_state': int(final_event.fpga_state),
            'event_type': int(final_event.event_type),
            'event_name': _rf_event_name(final_event.event_type),
            'flags': final_event.flags,
            'invalidation_reason': _rf_invalidation_reason(
                final_event.event_type, final_event.flags),
            'error_code': final_event.error_code,
            **_rf_event_validity_fields(final_event.event_type,
                                        final_event.flags,
                                        final_event.rfic_status,
                                        final_event.epoch_id),
        }

    def pybladerf_rx_transition_get_events(self, transaction_id) -> dict:
        """Повертає збережені події переходу у часовому порядку.

        Результат містить список `events` та `history_complete`. Останній
        буде False, якщо транзакція ще не завершена або її початок/кінець
        витіснено з обмеженого C-кольца.
        """
        cdef int _ng_rc
        cdef uint32_t _ng_a1
        cdef cbladerf.bladerf_rf_event events[64]
        cdef uint32_t event_count = 0
        cdef cbladerf.c_bool history_complete = False
        cdef int result
        cdef list event_list = []
        cdef cbladerf.bladerf_rf_event *event

        transaction_id = self.__validate_uint32(
            transaction_id, 'transaction_id', True)

        _ng_a1 = transaction_id
        with nogil:
            _ng_rc = cbladerf.bladerf_rx_transition_get_events(self.__bladerf_device, _ng_a1, events, 64, &event_count, &history_complete)
        result = _ng_rc
        # The C API reports the required count (which may exceed capacity)
        # and returns BLADERF_ERR_MEM while still copying the bounded prefix.
        # Keep that prefix for diagnostics, but never expose it as a complete
        # validity certificate. Other errors remain fatal.
        if result != 0 and result != cbladerf.BLADERF_ERR_MEM:
            raise_error('pybladerf_rx_transition_get_events()', result)
        if result == cbladerf.BLADERF_ERR_MEM:
            history_complete = False

        for i in range(min(event_count, 64)):
            event = &events[i]
            event_list.append({
                'host_monotonic_ns': event.host_monotonic_ns,
                'fpga_timestamp': event.fpga_timestamp,
                'transaction_id': event.transaction_id,
                'epoch_id': event.epoch_id,
                'requested_rx_lo_hz': event.requested_rx_lo_hz,
                'readback_rx_lo_hz': event.readback_rx_lo_hz,
                **_rf_event_frequency_fields(
                    event.event_type, event.requested_rx_lo_hz,
                    event.readback_rx_lo_hz),
                'rfic_status': event.rfic_status,
                'nios_failure_stage': _rf_event_nios_failure_stage(
                    event.event_type, event.flags, event.rfic_status),
                'fpga_state': int(event.fpga_state),
                'event_type': int(event.event_type),
                'event_name': _rf_event_name(event.event_type),
                'flags': event.flags,
                'invalidation_reason': _rf_invalidation_reason(
                    event.event_type, event.flags),
                'error_code': event.error_code,
                **_rf_event_validity_fields(event.event_type, event.flags,
                                            event.rfic_status,
                                            event.epoch_id),
            })
        if not history_complete:
            # A pending or overwritten transaction may retain a positive
            # event without its invalidating predecessor or terminal result.
            _mark_rf_event_validity_untrusted(event_list)
        _correlate_rx_invalidation_channel(event_list)
        return {'events': event_list,
                'history_complete': bool(history_complete)}

    def pybladerf_rx_transition_get_nios_timing(self, transaction_id) -> dict:
        """Return the NIOS RX fastlock duration retained for a transaction.

        Device duration and its four stage fields are raw module time-tamer
        ticks. They are separate from host-monotonic USB event timestamps.
        """
        cdef int _ng_rc
        cdef uint32_t _ng_a1
        cdef cbladerf.bladerf_rx_transition_nios_timing timing
        transaction_id = self.__validate_uint32(
            transaction_id, 'transaction_id', True)
        _ng_a1 = transaction_id
        with nogil:
            _ng_rc = cbladerf.bladerf_rx_transition_get_nios_timing(self.__bladerf_device, _ng_a1, &timing)
        result = _ng_rc
        raise_error('pybladerf_rx_transition_get_nios_timing()', result)
        return {
            'transaction_retained': bool(timing.transaction_retained),
            'nios_retune_observed': bool(timing.nios_retune_observed),
            'device_duration_valid': bool(timing.device_duration_valid),
            'device_duration_ticks': timing.device_duration_ticks,
            'timing_valid_mask': timing.timing_valid_mask,
            'profile_load_ticks': timing.profile_load_ticks,
            'gain_table_ticks': timing.gain_table_ticks,
            'pll_ticks': timing.pll_ticks,
            'other_ticks': timing.other_ticks,
            'gain_loader_active_ticks': timing.gain_loader_active_ticks,
            'gain_loader_gap_ticks': timing.gain_loader_gap_ticks,
            'gain_loader_spi_command_us': timing.gain_loader_spi_command_us,
            'gain_loader_arbiter_us': timing.gain_loader_arbiter_us,
        }

    def pybladerf_get_rfic_temperature(self) -> float:
        cdef int _ng_rc
        cdef float val
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rfic_temperature(self.__bladerf_device, &val)
        result = _ng_rc
        raise_error('pybladerf_get_rfic_temperature()', result)
        return val

    def pybladerf_set_gain_mode(self, channel, mode) -> None:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef cbladerf.bladerf_gain_mode _ng_a2
        channel = _validate_channel(channel)
        mode = _reject_boolean_enum(mode, 'mode')
        _ng_a1 = channel
        _ng_a2 = mode
        with nogil:
            _ng_rc = cbladerf.bladerf_set_gain_mode(self.__bladerf_device, _ng_a1, _ng_a2)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_gain_mode()', result)

    def pybladerf_get_gain_mode(self, channel) -> pybladerf_gain_mode:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef cbladerf.bladerf_gain_mode mode
        channel = _validate_channel(channel)
        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_get_gain_mode(self.__bladerf_device, _ng_a1, &mode)
        result = _ng_rc
        raise_error('pybladerf_get_gain_mode()', result)
        return pybladerf_gain_mode(mode)

    def pybladerf_get_gain_modes(self, channel) -> list[pybladerf_gain_mode]:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef const cbladerf.bladerf_gain_modes *modes_ptr
        channel = _validate_channel(channel)
        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_get_gain_modes(self.__bladerf_device, _ng_a1, &modes_ptr)
        result = _ng_rc
        raise_error('pybladerf_get_gain_modes()', result)
        return [pybladerf_gain_mode(modes_ptr[i].mode) for i in range(result)]

    def pybladerf_get_gain_range(self, channel) -> pybladerf_range:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef const cbladerf.bladerf_range ** _ng_a2
        gain_range = pybladerf_range()
        channel = _validate_channel(channel)
        _ng_a1 = channel
        _ng_a2 = gain_range.get_double_ptr()
        with nogil:
            _ng_rc = cbladerf.bladerf_get_gain_range(self.__bladerf_device, _ng_a1, _ng_a2)
        result = _ng_rc
        raise_error('pybladerf_get_gain_range()', result)
        return gain_range

    def pybladerf_set_gain_stage(self, channel, stage, gain) -> None:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef const char * _ng_a2
        cdef int _ng_a3
        channel = _validate_channel(channel)
        _ng_a1 = channel
        _ng_b2 = stage.encode('utf-8')
        _ng_a2 = _ng_b2
        _ng_a3 = gain
        with nogil:
            _ng_rc = cbladerf.bladerf_set_gain_stage(self.__bladerf_device, _ng_a1, _ng_a2, _ng_a3)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_gain_stage()', result)

    def pybladerf_get_gain_stage(self, channel, stage) -> int:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef const char * _ng_a2
        cdef int gain
        channel = _validate_channel(channel)
        _ng_a1 = channel
        _ng_b2 = stage.encode('utf-8')
        _ng_a2 = _ng_b2
        with nogil:
            _ng_rc = cbladerf.bladerf_get_gain_stage(self.__bladerf_device, _ng_a1, _ng_a2, &gain)
        result = _ng_rc
        raise_error('pybladerf_get_gain_stage()', result)
        return gain

    def pybladerf_get_gain_stage_range(self, channel, stage) -> pybladerf_range:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef const char * _ng_a2
        cdef const cbladerf.bladerf_range ** _ng_a3
        gain_stage_range = pybladerf_range()
        channel = _validate_channel(channel)
        _ng_a1 = channel
        _ng_b2 = stage.encode('utf-8')
        _ng_a2 = _ng_b2
        _ng_a3 = gain_stage_range.get_double_ptr()
        with nogil:
            _ng_rc = cbladerf.bladerf_get_gain_stage_range(self.__bladerf_device, _ng_a1, _ng_a2, _ng_a3)
        result = _ng_rc
        raise_error('pybladerf_get_gain_stage_range()', result)
        return gain_stage_range

    def pybladerf_get_gain_stages(self, channel) -> list[str]:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef const char *stages_ptr[16]
        channel = _validate_channel(channel)
        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_get_gain_stages(self.__bladerf_device, _ng_a1, stages_ptr, 16)
        result = _ng_rc
        raise_error('pybladerf_get_gain_stages()', result)
        return [stages_ptr[i].decode('utf-8') for i in range(result)]

    def pybladerf_set_sample_rate(self, channel, sample_rate) -> int:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef unsigned int _ng_a2
        cdef unsigned int actual_sample_rate
        channel = _validate_channel(channel)
        sample_rate = self.__validate_uint32(sample_rate, 'sample_rate', True)
        _ng_a1 = channel
        _ng_a2 = <unsigned int> sample_rate
        with nogil:
            _ng_rc = cbladerf.bladerf_set_sample_rate(self.__bladerf_device, _ng_a1, _ng_a2, &actual_sample_rate)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_sample_rate()', result)
        return actual_sample_rate

    def pybladerf_set_rational_sample_rate(self, channel, integer, num, den) -> tuple[int, int, int]:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef cbladerf.bladerf_rational_rate rate
        cdef cbladerf.bladerf_rational_rate actual_sample_rate

        integer = self.__validate_uint64(integer, 'integer')
        channel = _validate_channel(channel)
        num = self.__validate_uint64(num, 'num')
        den = self.__validate_uint64(den, 'den', True)
        rate.integer = <uint64_t> integer
        rate.num = <uint64_t> num
        rate.den = <uint64_t> den

        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_set_rational_sample_rate(self.__bladerf_device, _ng_a1, &rate, &actual_sample_rate)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_rational_sample_rate()', result)
        return actual_sample_rate.integer, actual_sample_rate.num, actual_sample_rate.den

    def pybladerf_get_sample_rate(self, channel) -> int:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef unsigned int sample_rate
        channel = _validate_channel(channel)
        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_get_sample_rate(self.__bladerf_device, _ng_a1, &sample_rate)
        result = _ng_rc
        raise_error('pybladerf_get_sample_rate()', result)
        return sample_rate

    def pybladerf_get_sample_rate_range(self, channel) -> pybladerf_range:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef const cbladerf.bladerf_range ** _ng_a2
        sample_rate_range = pybladerf_range()
        channel = _validate_channel(channel)
        _ng_a1 = channel
        _ng_a2 = sample_rate_range.get_double_ptr()
        with nogil:
            _ng_rc = cbladerf.bladerf_get_sample_rate_range(self.__bladerf_device, _ng_a1, _ng_a2)
        result = _ng_rc
        raise_error('pybladerf_get_sample_rate_range()', result)
        return sample_rate_range

    def pybladerf_get_rational_sample_rate(self, channel) -> tuple[int, int, int]:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef cbladerf.bladerf_rational_rate rate
        channel = _validate_channel(channel)
        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rational_sample_rate(self.__bladerf_device, _ng_a1, &rate)
        result = _ng_rc
        raise_error('pybladerf_get_rational_sample_rate()', result)
        return (rate.integer, rate.num, rate.den)

    def pybladerf_set_bandwidth(self, channel, bandwidth) -> int:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef unsigned int _ng_a2
        cdef unsigned int actual_bandwidth
        channel = _validate_channel(channel)
        bandwidth = self.__validate_uint32(bandwidth, 'bandwidth', True)
        _ng_a1 = channel
        _ng_a2 = <unsigned int> bandwidth
        with nogil:
            _ng_rc = cbladerf.bladerf_set_bandwidth(self.__bladerf_device, _ng_a1, _ng_a2, &actual_bandwidth)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_bandwidth()', result)
        return actual_bandwidth

    def pybladerf_get_bandwidth(self, channel) -> int:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef unsigned int bandwidth
        channel = _validate_channel(channel)
        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_get_bandwidth(self.__bladerf_device, _ng_a1, &bandwidth)
        result = _ng_rc
        raise_error('pybladerf_get_bandwidth()', result)
        return bandwidth

    def pybladerf_get_bandwidth_range(self, channel) -> pybladerf_range:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef const cbladerf.bladerf_range ** _ng_a2
        bandwidth_range = pybladerf_range()
        channel = _validate_channel(channel)
        _ng_a1 = channel
        _ng_a2 = bandwidth_range.get_double_ptr()
        with nogil:
            _ng_rc = cbladerf.bladerf_get_bandwidth_range(self.__bladerf_device, _ng_a1, _ng_a2)
        result = _ng_rc
        raise_error('pybladerf_get_bandwidth_range()', result)
        return bandwidth_range

    def pybladerf_select_band(self, channel, frequency) -> None:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef uint64_t _ng_a2
        channel = _validate_channel(channel)
        frequency = self.__validate_uint64(frequency, 'frequency', True)
        _ng_a1 = channel
        _ng_a2 = <uint64_t> frequency
        with nogil:
            _ng_rc = cbladerf.bladerf_select_band(self.__bladerf_device, _ng_a1, _ng_a2)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_select_band()', result)

    def pybladerf_set_frequency(self, channel, frequency) -> None:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef uint64_t _ng_a2
        channel = _validate_channel(channel)
        frequency = self.__validate_uint64(frequency, 'frequency', True)
        _ng_a1 = channel
        _ng_a2 = <uint64_t> frequency
        with nogil:
            _ng_rc = cbladerf.bladerf_set_frequency(self.__bladerf_device, _ng_a1, _ng_a2)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_frequency()', result)

    def pybladerf_get_frequency(self, channel) -> int:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef uint64_t frequency
        channel = _validate_channel(channel)
        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_get_frequency(self.__bladerf_device, _ng_a1, &frequency)
        result = _ng_rc
        raise_error('pybladerf_get_frequency()', result)
        return frequency

    def pybladerf_get_frequency_range(self, channel) -> pybladerf_range:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef const cbladerf.bladerf_range ** _ng_a2
        frequency_range = pybladerf_range()
        channel = _validate_channel(channel)
        _ng_a1 = channel
        _ng_a2 = frequency_range.get_double_ptr()
        with nogil:
            _ng_rc = cbladerf.bladerf_get_frequency_range(self.__bladerf_device, _ng_a1, _ng_a2)
        result = _ng_rc
        raise_error('pybladerf_get_frequency_range()', result)
        return frequency_range

    def pybladerf_get_loopback_modes(self) -> list[pybladerf_loopback]:
        cdef int _ng_rc
        cdef const cbladerf.bladerf_loopback_modes *modes_ptr
        with nogil:
            _ng_rc = cbladerf.bladerf_get_loopback_modes(self.__bladerf_device, &modes_ptr)
        result = _ng_rc
        raise_error('pybladerf_get_loopback_modes()', result)
        return [pybladerf_loopback(modes_ptr[i].mode) for i in range(result)]

    def pybladerf_is_loopback_mode_supported(self, mode) -> bool:
        mode = _reject_boolean_enum(mode, 'mode')
        return cbladerf.bladerf_is_loopback_mode_supported(self.__bladerf_device, mode)

    def pybladerf_set_loopback(self, lb) -> None:
        cdef int _ng_rc
        cdef cbladerf.bladerf_loopback _ng_a1
        lb = _reject_boolean_enum(lb, 'loopback')
        _ng_a1 = lb
        with nogil:
            _ng_rc = cbladerf.bladerf_set_loopback(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_loopback()', result)

    def pybladerf_get_loopback(self) -> pybladerf_loopback:
        cdef int _ng_rc
        cdef cbladerf.bladerf_loopback lb
        with nogil:
            _ng_rc = cbladerf.bladerf_get_loopback(self.__bladerf_device, &lb)
        result = _ng_rc
        raise_error('pybladerf_get_loopback()', result)
        return pybladerf_loopback(lb)

    def pybladerf_trigger_init(self, channel, trigger_signal) -> pybladerf_trigger:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef cbladerf.bladerf_trigger_signal _ng_a2
        cdef cbladerf.bladerf_trigger * _ng_a3
        cdef pybladerf_trigger trigger = pybladerf_trigger()
        channel = _validate_channel(channel)
        trigger_signal = _reject_boolean_enum(trigger_signal, 'trigger_signal')
        _ng_a1 = channel
        _ng_a2 = trigger_signal
        _ng_a3 = trigger.get_ptr()
        with nogil:
            _ng_rc = cbladerf.bladerf_trigger_init(self.__bladerf_device, _ng_a1, _ng_a2, _ng_a3)
        result = _ng_rc
        raise_error('pybladerf_trigger_init()', result)
        return trigger

    def pybladerf_trigger_arm(self, trigger: pybladerf_trigger, arm: bool) -> None:
        cdef int _ng_rc
        cdef const cbladerf.bladerf_trigger * _ng_a1
        cdef c_bool _ng_a2
        cdef uint64_t _ng_a3
        cdef uint64_t _ng_a4
        _ng_a1 = trigger.get_ptr()
        _ng_a2 = arm
        _ng_a3 = <uint64_t> 0
        _ng_a4 = <uint64_t> 0
        with nogil:
            _ng_rc = cbladerf.bladerf_trigger_arm(self.__bladerf_device, _ng_a1, _ng_a2, _ng_a3, _ng_a4)
        result = _ng_rc
        _dispatch_rf_events_then_raise(self, 'pybladerf_trigger_arm()', result)

    def pybladerf_trigger_fire(self, trigger: pybladerf_trigger) -> None:
        cdef int _ng_rc
        cdef const cbladerf.bladerf_trigger * _ng_a1
        _ng_a1 = trigger.get_ptr()
        with nogil:
            _ng_rc = cbladerf.bladerf_trigger_fire(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        _dispatch_rf_events_then_raise(self, 'pybladerf_trigger_fire()', result)

    def pybladerf_trigger_state(self, trigger: pybladerf_trigger) -> tuple[bool, bool, bool]:
        cdef int _ng_rc
        cdef const cbladerf.bladerf_trigger * _ng_a1
        cdef c_bool is_armed, has_fired, fire_requested
        cdef uint64_t resv1, resv2
        _ng_a1 = trigger.get_ptr()
        with nogil:
            _ng_rc = cbladerf.bladerf_trigger_state(self.__bladerf_device, _ng_a1, &is_armed, &has_fired, &fire_requested, &resv1, &resv2)
        result = _ng_rc
        raise_error('pybladerf_trigger_state()', result)
        return (is_armed, has_fired, fire_requested)

    def pybladerf_set_rx_mux(self, mux) -> None:
        cdef int _ng_rc
        cdef cbladerf.bladerf_rx_mux _ng_a1
        mux = _reject_boolean_enum(mux, 'mux')
        _ng_a1 = mux
        with nogil:
            _ng_rc = cbladerf.bladerf_set_rx_mux(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_rx_mux()', result)

    def pybladerf_get_rx_mux(self) -> pybladerf_rx_mux:
        cdef int _ng_rc
        cdef cbladerf.bladerf_rx_mux mux
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rx_mux(self.__bladerf_device, &mux)
        result = _ng_rc
        raise_error('pybladerf_get_rx_mux()', result)
        return pybladerf_rx_mux(mux)

    def pybladerf_schedule_retune(self, channel, timestamp, frequency, quick_tune: pybladerf_quick_tune | None = None) -> None:
        cdef cbladerf.bladerf_quick_tune *c_quick_tune_ptr = NULL
        cdef pybladerf_quick_tune quick_tune_link
        cdef int c_channel
        if isinstance(quick_tune, pybladerf_quick_tune):
            quick_tune_link = quick_tune
            c_quick_tune_ptr = <cbladerf.bladerf_quick_tune*> quick_tune_link.get_ptr()

        cdef uint64_t c_timestamp
        cdef uint64_t c_frequency
        cdef int result

        c_channel = _validate_channel(channel)
        timestamp = self.__validate_uint64(timestamp, 'timestamp')
        frequency = self.__validate_uint64(frequency, 'frequency', True)
        c_timestamp = <uint64_t> timestamp
        c_frequency = <uint64_t> frequency
        with nogil:
            result = cbladerf.bladerf_schedule_retune(self.__bladerf_device, c_channel, c_timestamp, c_frequency, c_quick_tune_ptr)
        # libbladeRF revokes the current RX certificate before inserting a
        # scheduled RX retune. Deliver that invalidation to Python subscribers
        # on the same API call, including when the native call fails after
        # recording the invalidation event.
        _dispatch_rf_events_then_raise(self, 'pybladerf_schedule_retune()', result)

    def pybladerf_cancel_scheduled_retunes(self, channel) -> None:
        cdef int _ng_rc
        cdef int _ng_a1
        channel = _validate_channel(channel)
        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_cancel_scheduled_retunes(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        _dispatch_rf_events_then_raise(
            self, 'pybladerf_cancel_scheduled_retunes()', result)

    def pybladerf_get_quick_tune(self, channel) -> pybladerf_quick_tune:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef cbladerf.bladerf_quick_tune * _ng_a2
        cdef pybladerf_quick_tune quick_tune = pybladerf_quick_tune()
        channel = _validate_channel(channel)
        _ng_a1 = channel
        _ng_a2 = quick_tune.get_ptr()
        with nogil:
            _ng_rc = cbladerf.bladerf_get_quick_tune(self.__bladerf_device, _ng_a1, _ng_a2)
        result = _ng_rc
        raise_error('pybladerf_get_quick_tune()', result)
        return quick_tune

    def pybladerf_free_quick_tune(self, channel, quick_tune) -> None:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef pybladerf_quick_tune quick_tune_link
        cdef const cbladerf.bladerf_quick_tune * _ng_a2
        if not isinstance(quick_tune, pybladerf_quick_tune):
            raise TypeError('quick_tune must be a pybladerf_quick_tune')
        quick_tune_link = quick_tune
        channel = _validate_channel(channel)
        _ng_a1 = channel
        _ng_a2 = quick_tune_link.get_ptr()
        with nogil:
            _ng_rc = cbladerf.bladerf_free_quick_tune(self.__bladerf_device, _ng_a1, _ng_a2)
        result = _ng_rc
        raise_error('pybladerf_free_quick_tune()', result)

    def pybladerf_reset_quick_tunes(self, channel) -> None:
        cdef int _ng_rc
        cdef int _ng_a1
        channel = _validate_channel(channel)
        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_reset_quick_tunes(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        raise_error('pybladerf_reset_quick_tunes()', result)

    def pybladerf_get_quick_tune_profile(self, channel, quick_tune) -> bytes:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef pybladerf_quick_tune quick_tune_link
        cdef const cbladerf.bladerf_quick_tune * _ng_a2
        cdef uint8_t profile[cbladerf.BLADERF_QUICK_TUNE_PROFILE_LEN]
        if not isinstance(quick_tune, pybladerf_quick_tune):
            raise TypeError('quick_tune must be a pybladerf_quick_tune')
        quick_tune_link = quick_tune
        channel = _validate_channel(channel)
        _ng_a1 = channel
        _ng_a2 = quick_tune_link.get_ptr()
        with nogil:
            _ng_rc = cbladerf.bladerf_get_quick_tune_profile(self.__bladerf_device, _ng_a1, _ng_a2, profile)
        result = _ng_rc
        raise_error('pybladerf_get_quick_tune_profile()', result)
        return bytes(profile[:cbladerf.BLADERF_QUICK_TUNE_PROFILE_LEN])

    def pybladerf_load_quick_tune_profile(self, channel, profile, nios_slot) -> pybladerf_quick_tune:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef uint16_t _ng_a3
        cdef uint8_t c_profile[cbladerf.BLADERF_QUICK_TUNE_PROFILE_LEN]
        cdef pybladerf_quick_tune quick_tune = pybladerf_quick_tune()
        cdef cbladerf.bladerf_quick_tune * _ng_a4
        cdef const unsigned char[::1] view
        if not isinstance(profile, (bytes, bytearray)):
            raise TypeError('profile must be bytes from pybladerf_get_quick_tune_profile()')
        if len(profile) != cbladerf.BLADERF_QUICK_TUNE_PROFILE_LEN:
            raise ValueError(f'profile must be {cbladerf.BLADERF_QUICK_TUNE_PROFILE_LEN} bytes, got {len(profile)}')
        if isinstance(nios_slot, bool) or not isinstance(nios_slot, int) or \
                not 0 <= nios_slot < cbladerf.BLADERF_QUICK_TUNE_NIOS_SLOTS:
            raise ValueError(f'nios_slot must be an int in [0, {cbladerf.BLADERF_QUICK_TUNE_NIOS_SLOTS})')
        view = profile
        memcpy(c_profile, &view[0], cbladerf.BLADERF_QUICK_TUNE_PROFILE_LEN)
        channel = _validate_channel(channel)
        _ng_a1 = channel
        _ng_a3 = <uint16_t> nios_slot
        _ng_a4 = quick_tune.get_ptr()
        with nogil:
            _ng_rc = cbladerf.bladerf_load_quick_tune_profile(self.__bladerf_device, _ng_a1, c_profile, _ng_a3, _ng_a4)
        result = _ng_rc
        raise_error('pybladerf_load_quick_tune_profile()', result)
        return quick_tune

    def pybladerf_rx_sweep_begin(self, channel, settle_samples) -> None:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef uint64_t _ng_a2
        channel = _validate_channel(channel)
        settle_samples = self.__validate_uint64(settle_samples, 'settle_samples')
        _ng_a1 = channel
        _ng_a2 = settle_samples
        with nogil:
            _ng_rc = cbladerf.bladerf_rx_sweep_begin(self.__bladerf_device, _ng_a1, _ng_a2)
        raise_error('pybladerf_rx_sweep_begin()', _ng_rc)

    def pybladerf_rx_sweep_schedule(self, channel, timestamp, frequency, quick_tune) -> int:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef uint64_t _ng_a2
        cdef uint64_t _ng_a3
        cdef pybladerf_quick_tune quick_tune_link
        cdef const cbladerf.bladerf_quick_tune *_ng_a4
        cdef uint32_t sequence = 0
        if not isinstance(quick_tune, pybladerf_quick_tune):
            raise TypeError('quick_tune must be a pybladerf_quick_tune')
        quick_tune_link = quick_tune
        channel = _validate_channel(channel)
        timestamp = self.__validate_uint64(timestamp, 'timestamp', True)
        frequency = self.__validate_uint64(frequency, 'frequency', True)
        _ng_a1 = channel
        _ng_a2 = timestamp
        _ng_a3 = frequency
        _ng_a4 = quick_tune_link.get_ptr()
        with nogil:
            _ng_rc = cbladerf.bladerf_rx_sweep_schedule(self.__bladerf_device, _ng_a1, _ng_a2, _ng_a3, _ng_a4, &sequence)
        raise_error('pybladerf_rx_sweep_schedule()', _ng_rc)
        return sequence

    def pybladerf_rx_sweep_completions(self, channel, max_records=256) -> list:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef unsigned int _ng_a3
        cdef unsigned int count = 0
        cdef cbladerf.bladerf_rx_sweep_record *records
        cdef unsigned int i
        if isinstance(max_records, bool) or not isinstance(max_records, int) or not 0 < max_records <= 4096:
            raise ValueError('max_records must be an int in [1, 4096]')
        channel = _validate_channel(channel)
        _ng_a1 = channel
        _ng_a3 = max_records
        records = <cbladerf.bladerf_rx_sweep_record *> malloc(_ng_a3 * sizeof(cbladerf.bladerf_rx_sweep_record))
        if records == NULL:
            raise MemoryError('Unable to allocate RX sweep records')
        try:
            with nogil:
                _ng_rc = cbladerf.bladerf_rx_sweep_completions(self.__bladerf_device, _ng_a1, records, _ng_a3, &count)
            raise_error('pybladerf_rx_sweep_completions()', _ng_rc)
            return [_rx_sweep_record_dict(&records[i]) for i in range(count)]
        finally:
            free(records)

    def pybladerf_rx_sweep_end(self, channel) -> None:
        cdef int _ng_rc
        cdef int _ng_a1
        channel = _validate_channel(channel)
        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_rx_sweep_end(self.__bladerf_device, _ng_a1)
        raise_error('pybladerf_rx_sweep_end()', _ng_rc)

    def pybladerf_set_correction(self, channel, correction, value) -> None:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef cbladerf.bladerf_correction _ng_a2
        cdef int16_t _ng_a3
        channel = _validate_channel(channel)
        correction = _reject_boolean_enum(correction, 'correction')
        if correction in (pybladerf_correction.PYBLADERF_CORR_DCOFF_I,
                          pybladerf_correction.PYBLADERF_CORR_DCOFF_Q):
            if not _is_integer_value(value) or \
                    value < -2048 or value > 2048:
                raise ValueError('DC offset correction must be in [-2048, 2048]')
        elif correction in (pybladerf_correction.PYBLADERF_CORR_PHASE,
                            pybladerf_correction.PYBLADERF_CORR_GAIN):
            if not _is_integer_value(value) or \
                    value < -4096 or value > 4096:
                raise ValueError('phase/gain correction must be in [-4096, 4096]')
        else:
            raise ValueError('unsupported correction type')
        _ng_a1 = channel
        _ng_a2 = correction
        _ng_a3 = <int16_t> value
        with nogil:
            _ng_rc = cbladerf.bladerf_set_correction(self.__bladerf_device, _ng_a1, _ng_a2, _ng_a3)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_correction()', result)

    def pybladerf_get_correction(self, channel, correction) -> int:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef cbladerf.bladerf_correction _ng_a2
        cdef int16_t value
        channel = _validate_channel(channel)
        correction = _reject_boolean_enum(correction, 'correction')
        _ng_a1 = channel
        _ng_a2 = correction
        with nogil:
            _ng_rc = cbladerf.bladerf_get_correction(self.__bladerf_device, _ng_a1, _ng_a2, &value)
        result = _ng_rc
        raise_error('pybladerf_get_correction()', result)
        return value

    def pybladerf_set_rx_tracking_config(self, bbdc_enable, rfdc_enable,
                                         qec_mask) -> None:
        cdef int _ng_rc
        cdef c_bool _ng_a1
        cdef c_bool _ng_a2
        cdef uint8_t _ng_a3
        if not isinstance(qec_mask, int) or isinstance(qec_mask, bool) or \
                qec_mask < 0 or qec_mask > 3:
            raise ValueError('qec_mask must be an integer in [0, 3]')
        _ng_a1 = bool(bbdc_enable)
        _ng_a2 = bool(rfdc_enable)
        _ng_a3 = <uint8_t> qec_mask
        with nogil:
            _ng_rc = cbladerf.bladerf_set_rx_tracking_config(self.__bladerf_device, _ng_a1, _ng_a2, _ng_a3)
        result = _ng_rc
        _dispatch_rf_events_then_raise(
            self, 'pybladerf_set_rx_tracking_config()', result)

    def pybladerf_set_bist_tone(self, mode, frequency_hz, level_db,
                                channel_mask=0) -> None:
        cdef int _ng_rc
        cdef cbladerf.bladerf_bist_tone_mode _ng_a1
        cdef uint32_t _ng_a2
        cdef uint32_t _ng_a3
        cdef uint8_t _ng_a4
        mode = _reject_boolean_enum(mode, 'mode')
        if mode not in (cbladerf.BLADERF_BIST_TONE_DISABLE,
                        cbladerf.BLADERF_BIST_TONE_TX,
                        cbladerf.BLADERF_BIST_TONE_RX):
            raise ValueError('mode must select BIST disable, TX, or RX')
        frequency_hz = self.__validate_uint32(frequency_hz, 'frequency_hz')
        level_db = self.__validate_uint32(level_db, 'level_db')
        channel_mask = self.__validate_uint32(channel_mask, 'channel_mask')
        if channel_mask > 0x0f:
            raise ValueError('channel_mask must fit four channel-data bits')
        _ng_a1 = <cbladerf.bladerf_bist_tone_mode>mode
        _ng_a2 = frequency_hz
        _ng_a3 = level_db
        _ng_a4 = <uint8_t>channel_mask
        with nogil:
            _ng_rc = cbladerf.bladerf_set_bist_tone(self.__bladerf_device, _ng_a1, _ng_a2, _ng_a3, _ng_a4)
        result = _ng_rc
        _dispatch_rf_events_then_raise(self, 'pybladerf_set_bist_tone()',
                                       result)

    def pybladerf_get_rx_tracking_config(self) -> tuple[bool, bool, int]:
        cdef int _ng_rc
        cdef c_bool bbdc_enable
        cdef c_bool rfdc_enable
        cdef uint8_t qec_mask
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rx_tracking_config(self.__bladerf_device, &bbdc_enable, &rfdc_enable, &qec_mask)
        result = _ng_rc
        raise_error('pybladerf_get_rx_tracking_config()', result)
        return bool(bbdc_enable), bool(rfdc_enable), qec_mask

    def pybladerf_get_rx_bbdc_tracking_words(self, channel) -> tuple[int, int]:
        """Read the latched raw 15-bit BB-DC tracking I/Q words for RX1/RX2."""
        cdef int _ng_rc
        cdef int _ng_a1
        cdef uint16_t i_word
        cdef uint16_t q_word
        channel = _validate_channel(channel)
        if channel not in (PYBLADERF_CHANNEL_RX(0), PYBLADERF_CHANNEL_RX(1)):
            raise ValueError('BB-DC tracking words require RX1 or RX2 channel')
        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rx_bbdc_tracking_words(self.__bladerf_device, _ng_a1, &i_word, &q_word)
        result = _ng_rc
        raise_error('pybladerf_get_rx_bbdc_tracking_words()', result)
        return i_word, q_word

    def pybladerf_set_rx_corrections_bypass(self, bypass) -> None:
        cdef int _ng_rc
        cdef c_bool _ng_a1
        _ng_a1 = bool(bypass)
        with nogil:
            _ng_rc = cbladerf.bladerf_set_rx_corrections_bypass(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        _dispatch_rf_events_then_raise(
            self, 'pybladerf_set_rx_corrections_bypass()', result)

    def pybladerf_set_rx_qec_tracking(self, channel, enable) -> None:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef c_bool _ng_a2
        channel = _validate_channel(channel)
        if channel not in (PYBLADERF_CHANNEL_RX(0), PYBLADERF_CHANNEL_RX(1)):
            raise ValueError('QEC tracking requires RX1 or RX2 channel')
        _ng_a1 = channel
        _ng_a2 = bool(enable)
        with nogil:
            _ng_rc = cbladerf.bladerf_set_rx_qec_tracking(self.__bladerf_device, _ng_a1, _ng_a2)
        result = _ng_rc
        _dispatch_rf_events_then_raise(
            self, 'pybladerf_set_rx_qec_tracking()', result)

    def pybladerf_get_rx_qec_tracking(self, channel) -> bool:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef c_bool enable
        channel = _validate_channel(channel)
        if channel not in (PYBLADERF_CHANNEL_RX(0), PYBLADERF_CHANNEL_RX(1)):
            raise ValueError('QEC tracking requires RX1 or RX2 channel')
        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rx_qec_tracking(self.__bladerf_device, _ng_a1, &enable)
        result = _ng_rc
        raise_error('pybladerf_get_rx_qec_tracking()', result)
        return bool(enable)

    def pybladerf_interleave_stream_buffer(self, layout: pybladerf_channel_layout, data_format: pybladerf_format, buffer_size: int, samples: np.ndarray[Any, Any]) -> None:
        self.__validate_interleave_buffer(
            layout, data_format, buffer_size, samples,
            'pybladerf_interleave_stream_buffer')
        result = cbladerf.bladerf_interleave_stream_buffer(layout, data_format, <unsigned int> buffer_size, <void*> <uintptr_t> samples.ctypes.data)
        raise_error('pybladerf_interleave_stream_buffer()', result)

    def pybladerf_deinterleave_stream_buffer(self, layout: pybladerf_channel_layout, data_format: pybladerf_format, buffer_size: int, samples: np.ndarray[Any, Any]) -> None:
        self.__validate_interleave_buffer(
            layout, data_format, buffer_size, samples,
            'pybladerf_deinterleave_stream_buffer')
        result = cbladerf.bladerf_deinterleave_stream_buffer(layout, data_format, <unsigned int> buffer_size, <void*> <uintptr_t> samples.ctypes.data)
        raise_error('pybladerf_deinterleave_stream_buffer()', result)

    def pybladerf_enable_module(self, channel, enable: bool) -> None:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef c_bool _ng_a2
        # libbladeRF tears the synchronous stream down when a direction is
        # disabled (rfic_host.c calls sync_deinit() on !dir_enable, and
        # bladerf1.c does the same).  This is documented behaviour, but
        # re-enabling the module does NOT bring the stream back: every
        # later bladerf_sync_tx()/sync_rx() then fails with
        #     "sync tx invalid: not initialized"
        # which gives no hint that sync_config() has to be repeated.
        #
        # Remember the last configuration per direction and restore it on
        # re-enable, so a disable/enable cycle keeps working.
        channel = _validate_channel(channel)
        _ng_a1 = channel
        _ng_a2 = enable
        with nogil:
            _ng_rc = cbladerf.bladerf_enable_module(self.__bladerf_device, _ng_a1, _ng_a2)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_enable_module()', result)

        direction = 1 if (channel & 1) else 0          # TX channels are odd
        if not enable:
            self.__sync_torn_down.add(direction)
            return
        if direction in self.__sync_torn_down:
            self.__sync_torn_down.discard(direction)
            if not self.__auto_reconfig:
                return
            cfg = self.__sync_config.get(direction)
            if cfg is not None:
                self.pybladerf_sync_config(*cfg)

    @property
    def auto_sync_reconfig(self) -> bool:
        """Whether re-enabling a direction repeats its last sync_config.

        On by default: without it every sync_tx/sync_rx after a
        disable/enable cycle fails with "not initialized". Turn it off to
        measure the library's own behaviour, or to drive sync_config by
        hand.
        """
        return self.__auto_reconfig

    @auto_sync_reconfig.setter
    def auto_sync_reconfig(self, value: bool) -> None:
        self.__auto_reconfig = bool(value)

    def pybladerf_get_timestamp(self, direction) -> int:
        cdef int _ng_rc
        cdef cbladerf.bladerf_direction _ng_a1
        cdef uint64_t timestamp
        direction = _reject_boolean_enum(direction, 'direction')
        _ng_a1 = direction
        with nogil:
            _ng_rc = cbladerf.bladerf_get_timestamp(self.__bladerf_device, _ng_a1, &timestamp)
        result = _ng_rc
        raise_error('pybladerf_get_timestamp()', result)
        return timestamp

    def pybladerf_get_loss_event_count(self, direction) -> int:
        '''Loss EPISODES the FPGA counted, per direction.

        Episodes, not samples: an unbroken run of overflow increments this
        once however long it lasts. Do not scale it into a sample count.

        Not the same as the OVERRUN metadata flag: that one is computed on
        the host from USB queue state and never reads the fabric, so a loss
        the FPGA absorbed on its own leaves it clear.

        Cleared by enable_module(True) -- a difference across an enable
        boundary is meaningless. Monotonic within one enabled session.
        '''
        cdef int _ng_rc
        cdef cbladerf.bladerf_direction _ng_a1
        cdef uint64_t count
        direction = _reject_boolean_enum(direction, 'direction')
        _ng_a1 = direction
        with nogil:
            _ng_rc = cbladerf.bladerf_get_loss_event_count(self.__bladerf_device, _ng_a1, &count)
        result = _ng_rc
        raise_error('pybladerf_get_loss_event_count()', result)
        return count

    def pybladerf_sync_config(self, layout, data_format, num_buffers, buffer_size, num_transfers, stream_timeout) -> None:
        cdef int _ng_rc
        cdef cbladerf.bladerf_channel_layout _ng_a1
        cdef cbladerf.bladerf_format _ng_a2
        cdef unsigned int _ng_a3
        cdef unsigned int _ng_a4
        cdef unsigned int _ng_a5
        cdef unsigned int _ng_a6
        layout = _reject_boolean_enum(layout, 'layout')
        data_format = _reject_boolean_enum(data_format, 'data_format')
        num_buffers = self.__validate_uint32(num_buffers, 'num_buffers', True)
        # Native sync_config treats zero as "choose a valid default buffer".
        buffer_size = self.__validate_uint32(buffer_size, 'buffer_size')
        num_transfers = self.__validate_uint32(num_transfers, 'num_transfers', True)
        stream_timeout = self.__validate_uint32(stream_timeout, 'stream_timeout')
        _ng_a1 = layout
        _ng_a2 = data_format
        _ng_a3 = <unsigned int> num_buffers
        _ng_a4 = <unsigned int> buffer_size
        _ng_a5 = <unsigned int> num_transfers
        _ng_a6 = <unsigned int> stream_timeout
        with nogil:
            _ng_rc = cbladerf.bladerf_sync_config(self.__bladerf_device, _ng_a1, _ng_a2, _ng_a3, _ng_a4, _ng_a5, _ng_a6)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_sync_config()', result)

        # Keep the settings so pybladerf_enable_module() can restore the
        # stream after libbladeRF tears it down on disable.
        direction = 1 if (int(layout) & 1) else 0      # TX layouts are odd
        self.__sync_config[direction] = (layout, data_format, num_buffers,
                                         buffer_size, num_transfers,
                                         stream_timeout)
        self.__sync_torn_down.discard(direction)

    def pybladerf_sync_tx(self, samples: np.ndarray[Any, Any], num_samples, metadata: pybladerf_metadata | None = None, timeout_ms=0) -> None:
        cdef cbladerf.bladerf_metadata *c_metadata_ptr = NULL
        cdef pybladerf_metadata metadata_link

        self.__validate_sync_sample_buffer(samples, num_samples, timeout_ms, 1,
                                           'pybladerf_sync_tx')

        if isinstance(metadata, pybladerf_metadata):
            metadata_link = metadata
            c_metadata_ptr = <cbladerf.bladerf_metadata*> metadata_link.get_ptr()
        else:
            self.__check_metadata_required(1, 'pybladerf_sync_tx')

        cdef unsigned int c_num_samples = <unsigned int> num_samples
        cdef unsigned int c_timeout_ms = <unsigned int> timeout_ms
        cdef void *c_samples_ptr = <void*> <uintptr_t> samples.ctypes.data
        cdef int result

        with nogil:
            result = cbladerf.bladerf_sync_tx(self.__bladerf_device, c_samples_ptr, c_num_samples, c_metadata_ptr, c_timeout_ms)
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_sync_tx()', result)

    def pybladerf_sync_rx(self, samples: np.ndarray[Any, Any], num_samples, metadata: pybladerf_metadata | None = None, timeout_ms=0) -> None:
        cdef cbladerf.bladerf_metadata *c_metadata_ptr = NULL
        cdef pybladerf_metadata metadata_link

        self.__validate_sync_sample_buffer(samples, num_samples, timeout_ms, 0,
                                           'pybladerf_sync_rx')

        if isinstance(metadata, pybladerf_metadata):
            metadata_link = metadata
            c_metadata_ptr = <cbladerf.bladerf_metadata*> metadata_link.get_ptr()
        else:
            self.__check_metadata_required(0, 'pybladerf_sync_rx')

        cdef unsigned int c_num_samples = <unsigned int> num_samples
        cdef unsigned int c_timeout_ms = <unsigned int> timeout_ms
        cdef void *c_samples_ptr = <void*> <uintptr_t> samples.ctypes.data
        cdef int result

        with nogil:
            result = cbladerf.bladerf_sync_rx(self.__bladerf_device, c_samples_ptr, c_num_samples, c_metadata_ptr, c_timeout_ms)
        self._complete_sync_rx(result, samples, num_samples)

    def _complete_sync_rx(self, int result, samples, num_samples) -> None:
        """Decide whether a returned sync_rx block may reach the caller.

        The block is already in ``samples``; what is still open is whether an
        RF event recorded before this decision revokes it. If another thread
        (the event poller, or a second reader) is delivering a batch right
        now, wait for that batch to finish and then drain the rest here, so
        the decision always covers every event up to this point. Refusing
        instead turned a routine poller tick into a spurious failure of a
        valid read once the event read stopped holding the GIL.

        Waiting is deadlock-free as long as sync_rx is not called while
        holding a lock that an RF event callback takes; a callback that
        itself calls sync_rx re-enters as the active dispatcher and does
        not wait.
        """
        cdef bint events_dispatched
        if result != 0:
            # sync_rx can return an error after copying a valid prefix. The
            # Python API raises below, so never leave an ambiguous partial
            # block in a caller-owned array on that failure path.
            _clear_sync_rx_output(samples, num_samples)
        try:
            events_dispatched = self.pybladerf_dispatch_rf_events(
                wait=(result == 0))
        except BaseException:
            if result == 0:
                _clear_sync_rx_output(samples, num_samples)
            raise
        if result == 0 and not events_dispatched:
            # Called from an RF event callback (its own batch is still being
            # delivered), or a subscriber failed on part of the history. Do
            # not return the native output buffer as application-valid data.
            _clear_sync_rx_output(samples, num_samples)
            raise_error('pybladerf_sync_rx() RF events pending',
                        cbladerf.BLADERF_ERR_UNEXPECTED)
        if result == 0 and self.pybladerf_rx_delivery_revoked():
            _clear_sync_rx_output(samples, num_samples)
            raise_error('pybladerf_sync_rx() RX delivery revoked by RF events ('
                        + str(self.__rx_delivery_revoked_reason) + ')',
                        cbladerf.BLADERF_ERR_UNEXPECTED)
        raise_error('pybladerf_sync_rx()', result)

    def __validate_sync_sample_buffer(self, samples, num_samples,
                                      timeout_ms, direction: int,
                                      caller: str) -> None:
        """Validate the raw NumPy storage before passing it to libbladeRF.

        The native API receives a pointer and a sample count independently;
        it cannot know whether the Python array is large enough or contiguous.
        The native sync API counts complex channel samples; X2 therefore
        requires an even count, with both channels already included in it.
        """
        if not isinstance(samples, np.ndarray):
            raise TypeError(f'{caller}(): samples must be a NumPy array')
        if not samples.flags.c_contiguous:
            raise ValueError(f'{caller}(): samples must be C-contiguous')
        if direction == 0 and not samples.flags.writeable:
            raise ValueError(f'{caller}(): RX samples must be writable')
        if not _is_integer_value(num_samples) or \
                num_samples < 0 or num_samples > 0xFFFFFFFF:
            raise ValueError(f'{caller}(): num_samples must fit uint32')
        if not _is_integer_value(timeout_ms) or \
                timeout_ms < 0 or timeout_ms > 0xFFFFFFFF:
            raise ValueError(f'{caller}(): timeout_ms must fit uint32')

        cfg = self.__sync_config.get(direction)
        expected_dtype = None
        if cfg is not None:
            layout, data_format = cfg[0], int(cfg[1])
            if int(layout) in (int(pybladerf_channel_layout.PYBLADERF_RX_X2),
                               int(pybladerf_channel_layout.PYBLADERF_TX_X2)) and \
                    num_samples % 2 != 0:
                raise ValueError(
                    f'{caller}(): X2 transfers require an even sample count')
            if data_format in (
                    int(pybladerf_format.PYBLADERF_FORMAT_SC16_Q11),
                    int(pybladerf_format.PYBLADERF_FORMAT_SC16_Q11_META)):
                expected_dtype = np.dtype(np.int16)
            elif data_format in (
                    int(pybladerf_format.PYBLADERF_FORMAT_SC8_Q7),
                    int(pybladerf_format.PYBLADERF_FORMAT_SC8_Q7_META)):
                expected_dtype = np.dtype(np.int8)
            else:
                raise ValueError(
                    f'{caller}(): unsupported synchronous sample format')

        if expected_dtype is not None and samples.dtype != expected_dtype:
            raise TypeError(
                f'{caller}(): {expected_dtype} array required for configured '
                f'format, got {samples.dtype}')
        if expected_dtype is None and samples.dtype not in (
                np.dtype(np.int8), np.dtype(np.int16)):
            raise TypeError(
                f'{caller}(): samples must use int8 or int16 storage, got '
                f'{samples.dtype}')

        bytes_per_scalar = (expected_dtype.itemsize if expected_dtype is not None
                            else samples.dtype.itemsize)
        required_bytes = int(num_samples) * 2 * bytes_per_scalar
        if samples.nbytes < required_bytes:
            raise ValueError(
                f'{caller}(): buffer has {samples.nbytes} bytes, but '
                f'{required_bytes} are required for {num_samples} samples')

    def __validate_uint32(self, value, name: str,
                          positive: bool = False) -> int:
        minimum = 1 if positive else 0
        if not _is_integer_value(value) or value < minimum or \
                value > 0xFFFFFFFF:
            qualifier = 'positive uint32' if positive else 'uint32'
            raise ValueError(f'{name} must fit {qualifier}')
        return int(value)

    def __validate_uint16(self, value, name: str) -> int:
        if not _is_integer_value(value) or value < 0 or \
                value > 0xFFFF:
            raise ValueError(f'{name} must fit uint16')
        return int(value)

    def __validate_uint8(self, value, name: str) -> int:
        if not _is_integer_value(value) or value < 0 or \
                value > 0xFF:
            raise ValueError(f'{name} must fit uint8')
        return int(value)

    def __validate_uint64(self, value, name: str,
                          positive: bool = False) -> int:
        minimum = 1 if positive else 0
        if not _is_integer_value(value) or value < minimum or \
                value > 0xFFFFFFFFFFFFFFFF:
            qualifier = 'positive uint64' if positive else 'uint64'
            raise ValueError(f'{name} must fit {qualifier}')
        return int(value)

    def __validate_async_sample_buffer(self, stream, buffer,
                                       caller: str) -> None:
        cdef pybladerf_stream stream_obj
        if not isinstance(stream, pybladerf_stream):
            raise ValueError(f'{caller}(): stream is not initialized')
        stream_obj = <pybladerf_stream> stream
        if stream_obj.get_ptr() == NULL:
            raise ValueError(f'{caller}(): stream is not initialized')
        if not isinstance(buffer, np.ndarray) or \
                not buffer.flags.c_contiguous:
            raise ValueError(f'{caller}(): buffer must be a C-contiguous array')

        if stream_obj.data_format == pybladerf_format.PYBLADERF_FORMAT_SC16_Q11:
            expected_dtype = np.dtype(np.int16)
            bytes_per_sample = 4
        elif stream_obj.data_format == pybladerf_format.PYBLADERF_FORMAT_SC8_Q7:
            expected_dtype = np.dtype(np.int8)
            bytes_per_sample = 2
        else:
            raise ValueError(f'{caller}(): unsupported stream sample format')

        if buffer.dtype != expected_dtype:
            raise TypeError(
                f'{caller}(): {expected_dtype} buffer required, got '
                f'{buffer.dtype}')
        required_bytes = stream_obj.samples_per_buffer * bytes_per_sample
        if buffer.nbytes < required_bytes:
            raise ValueError(
                f'{caller}(): buffer has {buffer.nbytes} bytes, but '
                f'{required_bytes} are required')

    def __validate_interleave_buffer(self, layout, data_format,
                                     buffer_size, samples,
                                     caller: str) -> None:
        layout = _reject_boolean_enum(layout, 'layout')
        data_format = _reject_boolean_enum(data_format, 'data_format')
        buffer_size = self.__validate_uint32(
            buffer_size, 'buffer_size', True)
        if not isinstance(samples, np.ndarray) or \
                not samples.flags.c_contiguous:
            raise ValueError(f'{caller}(): samples must be a C-contiguous array')

        if data_format in (
                pybladerf_format.PYBLADERF_FORMAT_SC16_Q11,
                pybladerf_format.PYBLADERF_FORMAT_SC16_Q11_META):
            expected_dtype = np.dtype(np.int16)
            bytes_per_sample = 4
        elif data_format in (
                pybladerf_format.PYBLADERF_FORMAT_SC8_Q7,
                pybladerf_format.PYBLADERF_FORMAT_SC8_Q7_META):
            expected_dtype = np.dtype(np.int8)
            bytes_per_sample = 2
        else:
            raise ValueError(f'{caller}(): unsupported sample format')

        if samples.dtype != expected_dtype:
            raise TypeError(
                f'{caller}(): {expected_dtype} array required, got '
                f'{samples.dtype}')
        if layout not in (
                pybladerf_channel_layout.PYBLADERF_RX_X1,
                pybladerf_channel_layout.PYBLADERF_TX_X1,
                pybladerf_channel_layout.PYBLADERF_RX_X2,
                pybladerf_channel_layout.PYBLADERF_TX_X2):
            raise ValueError(f'{caller}(): invalid channel layout')
        if layout in (
                pybladerf_channel_layout.PYBLADERF_RX_X2,
                pybladerf_channel_layout.PYBLADERF_TX_X2) and \
                buffer_size % 2 != 0:
            raise ValueError(f'{caller}(): X2 buffer size must be even')

        required_bytes = buffer_size * bytes_per_sample
        if samples.nbytes < required_bytes:
            raise ValueError(
                f'{caller}(): buffer has {samples.nbytes} bytes, but '
                f'{required_bytes} are required')

    def __check_metadata_required(self, direction: int, caller: str) -> None:
        """Refuse a metadata-format transfer that was given no metadata.

        A stream configured with a *_META format carries per-buffer
        timestamps and flags. Passing metadata=None leaves libbladeRF with
        nowhere to report them, so the caller silently loses the timestamp
        it needs and bladerf_get_timestamp() keeps returning 0. Nothing in
        the error path points at the real cause, so this reads as dead
        hardware rather than a mismatched call.

        Measured on a TX1 -> 50 dB pad -> RX1 loopback: with SC16_Q11 the
        frame timestamp stayed at 762229041 across 8 consecutive reads and
        get_timestamp() returned 0, so consecutive gain steps analysed the
        same buffer and the gain ladder came out non-monotonic.
        """
        cfg = self.__sync_config.get(direction)
        if cfg is None:
            return
        fmt = int(cfg[1])
        if fmt in (int(pybladerf_format.PYBLADERF_FORMAT_SC16_Q11_META),
                   int(pybladerf_format.PYBLADERF_FORMAT_SC8_Q7_META)):
            raise RuntimeError(
                f'{caller}(): stream is configured with a metadata format '
                f'({pybladerf_format(fmt)}) but metadata=None was passed. '
                'Timestamps and flags would be lost silently; pass a '
                'pybladerf_metadata instance.')

    def pybladerf_init_rx_stream(self, num_buffers: int, data_format: pybladerf_format, samples_per_buffer: int, num_transfers: int) -> pybladerf_stream:
        cdef int _ng_rc
        cdef cbladerf.bladerf_stream ** _ng_a1
        cdef size_t _ng_a2
        cdef cbladerf.bladerf_format _ng_a3
        cdef size_t _ng_a4
        cdef size_t _ng_a5
        cdef void * _ng_a6
        cdef cbladerf.bladerf_stream ** _ng_a7
        cdef size_t _ng_a8
        cdef cbladerf.bladerf_format _ng_a9
        cdef size_t _ng_a10
        cdef size_t _ng_a11
        cdef void * _ng_a12
        cdef pybladerf_stream pystream = pybladerf_stream()
        cdef pybladerf_async_data* async_data
        cdef void **buffers
        cdef int result = -1
        cdef cbladerf.bladerf_stream *c_stream

        data_format = _reject_boolean_enum(data_format, 'data_format')
        num_buffers = self.__validate_uint32(num_buffers, 'num_buffers', True)
        samples_per_buffer = self.__validate_uint32(
            samples_per_buffer, 'samples_per_buffer', True)
        num_transfers = self.__validate_uint32(num_transfers, 'num_transfers', True)
        if samples_per_buffer > 0x7FFFFFFF or num_transfers > num_buffers:
            raise raise_error('pybladerf_init_rx_stream', -8)
        if data_format not in (pybladerf_format.PYBLADERF_FORMAT_SC16_Q11,
                               pybladerf_format.PYBLADERF_FORMAT_SC8_Q7):
            raise raise_error('pybladerf_init_rx_stream', -8)

        self._begin_async_stream_creation()
        async_data = <pybladerf_async_data*> malloc(sizeof(pybladerf_async_data))
        if async_data == NULL:
            self._finish_async_stream_creation()
            raise MemoryError('Unable to allocate RX stream state')

        # SC16_Q11 carry 16-bit I and Q, so 4 bytes per sample;
        # SC8_Q7 formats carry 8-bit I and Q, so 2 bytes.
        async_data.bytes_per_sample = 2 if data_format in pybladerf_format.PYBLADERF_FORMAT_SC8_Q7 else 4
        async_data.package_size = USB_PACKAGE_SIZE_SS if self.pybladerf_device_speed() == pybladerf_dev_speed.PYBLADERF_DEVICE_SPEED_SUPER else USB_PACKAGE_SIZE_HS
        async_data.packages_per_buffer = samples_per_buffer // (async_data.package_size // async_data.bytes_per_sample)
        async_data.samples_per_package = (samples_per_buffer - PYMETADATA_HEADER_SIZE) // async_data.bytes_per_sample
        async_data.pystream = <void*>pystream
        async_data.tx_complete = False

        if data_format == pybladerf_format.PYBLADERF_FORMAT_SC16_Q11:
            _ng_a1 = pystream.get_double_ptr()
            _ng_a2 = <size_t> num_buffers
            _ng_a3 = data_format
            _ng_a4 = <size_t> samples_per_buffer
            _ng_a5 = <size_t> num_transfers
            _ng_a6 = <void*> async_data
            with nogil:
                _ng_rc = cbladerf.bladerf_init_stream(_ng_a1, self.__bladerf_device, __rx_callback_SC16_Q11, &buffers, _ng_a2, _ng_a3, _ng_a4, _ng_a5, _ng_a6)
            result = _ng_rc
        elif data_format == pybladerf_format.PYBLADERF_FORMAT_SC8_Q7:
            _ng_a7 = pystream.get_double_ptr()
            _ng_a8 = <size_t> num_buffers
            _ng_a9 = data_format
            _ng_a10 = <size_t> samples_per_buffer
            _ng_a11 = <size_t> num_transfers
            _ng_a12 = <void*> async_data
            with nogil:
                _ng_rc = cbladerf.bladerf_init_stream(_ng_a7, self.__bladerf_device, __rx_callback_SC8_Q7, &buffers, _ng_a8, _ng_a9, _ng_a10, _ng_a11, _ng_a12)
            result = _ng_rc
        if result < 0:
            free(async_data)
            self._finish_async_stream_creation()

        raise_error('pybladerf_init_rx_stream', result)
        try:
            self._finish_async_stream_creation(pystream)
        except BaseException:
            c_stream = pystream.get_ptr()
            with nogil:
                cbladerf.bladerf_deinit_stream(c_stream)
            free(async_data)
            raise
        Py_INCREF(pystream)
        return pystream

    def pybladerf_init_tx_stream(self, num_buffers: int, data_format: pybladerf_format, samples_per_buffer: int, num_transfers: int) -> pybladerf_stream:
        cdef int _ng_rc
        cdef cbladerf.bladerf_stream ** _ng_a1
        cdef size_t _ng_a2
        cdef cbladerf.bladerf_format _ng_a3
        cdef size_t _ng_a4
        cdef size_t _ng_a5
        cdef void * _ng_a6
        cdef cbladerf.bladerf_stream ** _ng_a7
        cdef size_t _ng_a8
        cdef cbladerf.bladerf_format _ng_a9
        cdef size_t _ng_a10
        cdef size_t _ng_a11
        cdef void * _ng_a12
        cdef pybladerf_stream pystream = pybladerf_stream()
        cdef pybladerf_async_data* async_data
        cdef void **buffers
        cdef int result = -1
        cdef cbladerf.bladerf_stream *c_stream

        data_format = _reject_boolean_enum(data_format, 'data_format')
        num_buffers = self.__validate_uint32(num_buffers, 'num_buffers', True)
        samples_per_buffer = self.__validate_uint32(
            samples_per_buffer, 'samples_per_buffer', True)
        num_transfers = self.__validate_uint32(num_transfers, 'num_transfers', True)
        if samples_per_buffer > 0x7FFFFFFF or num_transfers > num_buffers:
            raise raise_error('pybladerf_init_tx_stream', -8)
        if data_format not in (pybladerf_format.PYBLADERF_FORMAT_SC16_Q11,
                               pybladerf_format.PYBLADERF_FORMAT_SC8_Q7):
            raise raise_error('pybladerf_init_tx_stream', -8)

        self._begin_async_stream_creation()
        async_data = <pybladerf_async_data*> malloc(sizeof(pybladerf_async_data))
        if async_data == NULL:
            self._finish_async_stream_creation()
            raise MemoryError('Unable to allocate TX stream state')

        # SC16_Q11 carry 16-bit I and Q, so 4 bytes per sample;
        # SC8_Q7 formats carry 8-bit I and Q, so 2 bytes.
        async_data.bytes_per_sample = 2 if data_format in pybladerf_format.PYBLADERF_FORMAT_SC8_Q7 else 4
        async_data.package_size = USB_PACKAGE_SIZE_SS if self.pybladerf_device_speed() == pybladerf_dev_speed.PYBLADERF_DEVICE_SPEED_SUPER else USB_PACKAGE_SIZE_HS
        async_data.packages_per_buffer = samples_per_buffer // (async_data.package_size // async_data.bytes_per_sample)
        async_data.samples_per_package = (samples_per_buffer - PYMETADATA_HEADER_SIZE) // async_data.bytes_per_sample
        async_data.pystream = <void*>pystream
        async_data.tx_complete = False

        if data_format == pybladerf_format.PYBLADERF_FORMAT_SC16_Q11:
            _ng_a1 = pystream.get_double_ptr()
            _ng_a2 = <size_t> num_buffers
            _ng_a3 = data_format
            _ng_a4 = <size_t> samples_per_buffer
            _ng_a5 = <size_t> num_transfers
            _ng_a6 = <void*> async_data
            with nogil:
                _ng_rc = cbladerf.bladerf_init_stream(_ng_a1, self.__bladerf_device, __tx_callback_SC16_Q11, &buffers, _ng_a2, _ng_a3, _ng_a4, _ng_a5, _ng_a6)
            result = _ng_rc
        elif data_format == pybladerf_format.PYBLADERF_FORMAT_SC8_Q7:
            _ng_a7 = pystream.get_double_ptr()
            _ng_a8 = <size_t> num_buffers
            _ng_a9 = data_format
            _ng_a10 = <size_t> samples_per_buffer
            _ng_a11 = <size_t> num_transfers
            _ng_a12 = <void*> async_data
            with nogil:
                _ng_rc = cbladerf.bladerf_init_stream(_ng_a7, self.__bladerf_device, __tx_callback_SC8_Q7, &buffers, _ng_a8, _ng_a9, _ng_a10, _ng_a11, _ng_a12)
            result = _ng_rc
        if result < 0:
            free(async_data)
            self._finish_async_stream_creation()

        raise_error('pybladerf_init_tx_stream', result)
        try:
            self._finish_async_stream_creation(pystream)
        except BaseException:
            c_stream = pystream.get_ptr()
            with nogil:
                cbladerf.bladerf_deinit_stream(c_stream)
            free(async_data)
            raise
        Py_INCREF(pystream)
        return pystream

    def pybladerf_start_stream(self, stream: pybladerf_stream, layout: pybladerf_channel_layout) -> None:
        cdef cbladerf.bladerf_stream *c_stream = stream.get_ptr()
        cdef cbladerf.bladerf_channel_layout c_layout
        cdef int result

        layout = _reject_boolean_enum(layout, 'layout')
        c_layout = layout
        with nogil:
            result = cbladerf.bladerf_start_stream(c_stream, c_layout)
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_start_stream()', result)

    def pybladerf_submit_stream_buffer(self, stream: pybladerf_stream, buffer: np.ndarray[Any, Any], timeout_ms: int) -> None:
        cdef cbladerf.bladerf_stream *c_stream
        cdef void *c_buffer
        cdef unsigned int c_timeout_ms
        cdef int result

        self.__validate_async_sample_buffer(stream, buffer,
                                            'pybladerf_submit_stream_buffer')
        c_timeout_ms = self.__validate_uint32(timeout_ms, 'timeout_ms')
        c_stream = stream.get_ptr()
        c_buffer = <void*> <uintptr_t> buffer.ctypes.data
        with nogil:
            result = cbladerf.bladerf_submit_stream_buffer(c_stream, c_buffer, c_timeout_ms)
        _dispatch_rf_events_then_raise(
            self, 'pybladerf_submit_stream_buffer()', result)

    def pybladerf_submit_stream_buffer_nb(self, stream: pybladerf_stream, buffer: np.ndarray[Any, Any]) -> None:
        cdef int _ng_rc
        cdef cbladerf.bladerf_stream * _ng_a1
        cdef void * _ng_a2
        self.__validate_async_sample_buffer(
            stream, buffer, 'pybladerf_submit_stream_buffer_nb')
        _ng_a1 = stream.get_ptr()
        _ng_a2 = <void*> <uintptr_t> buffer.ctypes.data
        with nogil:
            _ng_rc = cbladerf.bladerf_submit_stream_buffer_nb(_ng_a1, _ng_a2)
        result = _ng_rc
        _dispatch_rf_events_then_raise(
            self, 'pybladerf_submit_stream_buffer_nb()', result)

    def pybladerf_deinit_stream(self, stream: pybladerf_stream) -> None:
        cdef cbladerf.bladerf_stream *c_stream
        cdef pybladerf_async_data *async_data

        _reject_stream_callback_deinit(
            self.__stream_callback_thread_ids, threading.get_ident())
        _reject_rf_event_callback_deinit(
            self.__rf_event_dispatch_thread_id, threading.get_ident())
        c_stream = stream.get_ptr()

        if c_stream == NULL:
            return

        async_data = <pybladerf_async_data*> c_stream.user_data
        # Native teardown may wait for callbacks to finish. They need the GIL
        # to return from Python, so waiting here with the GIL held deadlocks a
        # concurrent stream thread.
        with nogil:
            cbladerf.bladerf_deinit_stream(c_stream)
        # libbladeRF owns its stream buffers, but user_data belongs to this
        # wrapper. Release it only after native deinit has joined callbacks.
        free(async_data)
        stream.get_double_ptr()[0] = NULL
        with self.__rf_event_lifecycle_lock:
            if stream in self.__async_streams:
                self.__async_streams.remove(stream)
        self.pybladerf_dispatch_rf_events()
        Py_DECREF(stream)

    def pybladerf_set_stream_timeout(self, direction, timeout) -> None:
        cdef int _ng_rc
        cdef cbladerf.bladerf_direction _ng_a1
        cdef unsigned int _ng_a2
        direction = _reject_boolean_enum(direction, 'direction')
        timeout = self.__validate_uint32(timeout, 'timeout')
        _ng_a1 = direction
        _ng_a2 = <unsigned int> timeout
        with nogil:
            _ng_rc = cbladerf.bladerf_set_stream_timeout(self.__bladerf_device, _ng_a1, _ng_a2)
        result = _ng_rc
        raise_error('pybladerf_set_stream_timeout()', result)

    def pybladerf_get_stream_timeout(self, direction) -> int:
        cdef int _ng_rc
        cdef cbladerf.bladerf_direction _ng_a1
        cdef unsigned int timeout
        direction = _reject_boolean_enum(direction, 'direction')
        _ng_a1 = direction
        with nogil:
            _ng_rc = cbladerf.bladerf_get_stream_timeout(self.__bladerf_device, _ng_a1, &timeout)
        result = _ng_rc
        raise_error('pybladerf_get_stream_timeout()', result)
        return timeout

    def pybladerf_device_reset(self) -> None:
        cdef int _ng_rc
        with nogil:
            _ng_rc = cbladerf.bladerf_device_reset(self.__bladerf_device)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_device_reset()', result)

    def pybladerf_load_fpga(self, fpga_file: str) -> None:
        """Load an FPGA image while RX/TX modules are disabled.

        The current RX epoch is invalidated first. RX remains uncertified
        until the caller configures RX and completes a new event transition.
        """
        cdef int _ng_rc
        cdef const char * _ng_a1
        _ng_b1 = fpga_file.encode('utf-8')
        _ng_a1 = _ng_b1
        with nogil:
            _ng_rc = cbladerf.bladerf_load_fpga(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_load_fpga()', result)

    def pybladerf_jump_to_bootloader(self) -> None:
        """Enter the FX3 bootloader after revoking current RX validity."""
        cdef int _ng_rc
        with nogil:
            _ng_rc = cbladerf.bladerf_jump_to_bootloader(self.__bladerf_device)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_jump_to_bootloader()', result)

    def pybladerf_get_fw_log(self, filename: str | None = None) -> None:
        cdef int _ng_rc
        cdef char *c_filename = NULL
        if filename is not None:
            filename_bytes = filename.encode('utf-8')
            c_filename = filename_bytes

        with nogil:
            _ng_rc = cbladerf.bladerf_get_fw_log(self.__bladerf_device, c_filename)
        result = _ng_rc
        raise_error('pybladerf_get_fw_log()', result)

    def pybladerf_read_flash_bytes(self, address: int, count: int) -> bytes:
        cdef int _ng_rc
        cdef uint8_t * _ng_a1
        cdef uint32_t _ng_a2
        cdef uint32_t _ng_a3
        cdef bytearray buf = bytearray(count)
        cdef unsigned char[::1] view = buf
        _ng_a1 = &view[0]
        _ng_a2 = address
        _ng_a3 = count
        with nogil:
            _ng_rc = cbladerf.bladerf_read_flash_bytes(self.__bladerf_device, _ng_a1, _ng_a2, _ng_a3)
        result = _ng_rc
        raise_error('pybladerf_read_flash_bytes()', result)
        return bytes(buf)

    def pybladerf_set_vctcxo_tamer_mode(self, mode: pybladerf_vctcxo_tamer_mode) -> None:
        cdef int _ng_rc
        cdef cbladerf.bladerf_vctcxo_tamer_mode _ng_a1
        mode = _reject_boolean_enum(mode, 'mode')
        _ng_a1 = mode
        with nogil:
            _ng_rc = cbladerf.bladerf_set_vctcxo_tamer_mode(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_vctcxo_tamer_mode()', result)

    def pybladerf_get_vctcxo_tamer_mode(self) -> pybladerf_vctcxo_tamer_mode:
        cdef int _ng_rc
        cdef cbladerf.bladerf_vctcxo_tamer_mode mode
        with nogil:
            _ng_rc = cbladerf.bladerf_get_vctcxo_tamer_mode(self.__bladerf_device, &mode)
        result = _ng_rc
        raise_error('pybladerf_get_vctcxo_tamer_mode()', result)
        return pybladerf_vctcxo_tamer_mode(mode)

    def pybladerf_get_vctcxo_trim(self) -> int:
        cdef int _ng_rc
        cdef uint16_t trim
        with nogil:
            _ng_rc = cbladerf.bladerf_get_vctcxo_trim(self.__bladerf_device, &trim)
        result = _ng_rc
        raise_error('pybladerf_get_vctcxo_trim()', result)
        return trim

    def pybladerf_trim_dac_write(self, value: int) -> None:
        cdef int _ng_rc
        cdef uint16_t _ng_a1
        value = self.__validate_uint16(value, 'value')
        _ng_a1 = <uint16_t> value
        with nogil:
            _ng_rc = cbladerf.bladerf_trim_dac_write(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_trim_dac_write()', result)

    def pybladerf_trim_dac_read(self) -> int:
        cdef int _ng_rc
        cdef uint16_t value
        with nogil:
            _ng_rc = cbladerf.bladerf_trim_dac_read(self.__bladerf_device, &value)
        result = _ng_rc
        raise_error('pybladerf_trim_dac_read()', result)
        return value

    def pybladerf_set_tuning_mode(self, mode) -> None:
        cdef int _ng_rc
        cdef cbladerf.bladerf_tuning_mode _ng_a1
        mode = _reject_boolean_enum(mode, 'mode')
        _ng_a1 = mode
        with nogil:
            _ng_rc = cbladerf.bladerf_set_tuning_mode(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_tuning_mode()', result)

    def pybladerf_get_tuning_mode(self) -> pybladerf_tuning_mode:
        cdef int _ng_rc
        cdef cbladerf.bladerf_tuning_mode mode
        with nogil:
            _ng_rc = cbladerf.bladerf_get_tuning_mode(self.__bladerf_device, &mode)
        result = _ng_rc
        raise_error('pybladerf_get_tuning_mode()', result)
        return pybladerf_tuning_mode(mode)

    def pybladerf_read_trigger(self, channel, trigger_signal) -> int:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef cbladerf.bladerf_trigger_signal _ng_a2
        cdef uint8_t value
        channel = _validate_channel(channel)
        trigger_signal = _reject_boolean_enum(trigger_signal, 'trigger_signal')
        _ng_a1 = channel
        _ng_a2 = trigger_signal
        with nogil:
            _ng_rc = cbladerf.bladerf_read_trigger(self.__bladerf_device, _ng_a1, _ng_a2, &value)
        result = _ng_rc
        raise_error('pybladerf_read_trigger()', result)
        return value

    def pybladerf_write_trigger(self, channel, trigger_signal: pybladerf_trigger, value) -> None:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef cbladerf.bladerf_trigger_signal _ng_a2
        cdef uint8_t _ng_a3
        channel = _validate_channel(channel)
        value = self.__validate_uint8(value, 'value')
        _ng_a1 = channel
        _ng_a2 = trigger_signal
        _ng_a3 = <uint8_t> value
        with nogil:
            _ng_rc = cbladerf.bladerf_write_trigger(self.__bladerf_device, _ng_a1, _ng_a2, _ng_a3)
        result = _ng_rc
        _dispatch_rf_events_then_raise(self, 'pybladerf_write_trigger()', result)

    def pybladerf_set_rf_port(self, channel, port: str) -> None:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef const char * _ng_a2
        channel = _validate_channel(channel)
        _ng_a1 = channel
        _ng_b2 = port.encode('utf-8')
        _ng_a2 = _ng_b2
        with nogil:
            _ng_rc = cbladerf.bladerf_set_rf_port(self.__bladerf_device, _ng_a1, _ng_a2)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_rf_port()', result)

    def pybladerf_get_rf_port(self, channel) -> str:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef const char *port = NULL
        channel = _validate_channel(channel)
        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rf_port(self.__bladerf_device, _ng_a1, &port)
        result = _ng_rc
        raise_error('pybladerf_get_rf_port()', result)
        if port == NULL:
            raise RuntimeError('pybladerf_get_rf_port() returned a NULL port')
        return port.decode('utf-8')

    def pybladerf_get_rf_ports(self, channel) -> list[str]:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef int _ng_a2
        cdef const char **ports = NULL
        cdef int port_count
        cdef int i
        names = []

        channel = _validate_channel(channel)

        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rf_ports(self.__bladerf_device, _ng_a1, NULL, 0)
        result = _ng_rc
        raise_error('pybladerf_get_rf_ports()', result)
        port_count = result
        if port_count == 0:
            return names

        ports = <const char **> malloc(port_count * sizeof(const char *))
        if ports == NULL:
            raise MemoryError('Unable to allocate RF port list')

        try:
            _ng_a2 = channel
            with nogil:
                _ng_rc = cbladerf.bladerf_get_rf_ports(self.__bladerf_device, _ng_a2, ports, port_count)
            result = _ng_rc
            raise_error('pybladerf_get_rf_ports()', result)
            if result > port_count:
                raise RuntimeError(
                    'pybladerf_get_rf_ports() returned more ports than allocated')
            for i in range(result):
                if ports[i] == NULL:
                    raise RuntimeError(
                        'pybladerf_get_rf_ports() returned a NULL port name')
                names.append(ports[i].decode('utf-8'))
        finally:
            free(ports)

        return names

    def pybladerf_enable_feature(self, feature: pybladerf_feature, enable: bool) -> None:
        cdef int _ng_rc
        cdef cbladerf.bladerf_feature _ng_a1
        cdef c_bool _ng_a2
        feature = _reject_boolean_enum(feature, 'feature')
        _ng_a1 = feature
        _ng_a2 = enable
        with nogil:
            _ng_rc = cbladerf.bladerf_enable_feature(self.__bladerf_device, _ng_a1, _ng_a2)
        result = _ng_rc
        # Feature changes invalidate the shared RX data certificate in
        # libbladeRF. Deliver that event at the API boundary, including when
        # the native call reports an error after recording the invalidation.
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_enable_feature()', result)

    def pybladerf_get_feature(self) -> pybladerf_feature:
        cdef int _ng_rc
        cdef cbladerf.bladerf_feature feature
        with nogil:
            _ng_rc = cbladerf.bladerf_get_feature(self.__bladerf_device, &feature)
        result = _ng_rc
        raise_error('pybladerf_get_feature()', result)
        return pybladerf_feature(feature)

    # ---- BLADERF2 ---- #
    def pybladerf_get_bias_tee(self, channel) -> bool:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef c_bool enable
        channel = _validate_channel(channel)
        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_get_bias_tee(self.__bladerf_device, _ng_a1, &enable)
        result = _ng_rc
        raise_error('pybladerf_get_bias_tee()', result)
        return enable

    def pybladerf_set_bias_tee(self, channel, enable) -> None:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef c_bool _ng_a2
        channel = _validate_channel(channel)
        _ng_a1 = channel
        _ng_a2 = enable
        with nogil:
            _ng_rc = cbladerf.bladerf_set_bias_tee(self.__bladerf_device, _ng_a1, _ng_a2)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_bias_tee()', result)

    def pybladerf_config_gpio_read(self) -> int:
        """Read the FPGA configuration GPIO register.

        Carries the per-format mode bits (TIMESTAMP, PACKET, 8BIT_MODE,
        HIGHLY_PACKED) that both directions share. perform_format_config()
        writes the whole word from one direction's format, so this is where
        a stream configuration on one direction can clobber the mode the
        other direction needs.
        """
        cdef int _ng_rc
        cdef uint32_t value
        with nogil:
            _ng_rc = cbladerf.bladerf_config_gpio_read(self.__bladerf_device, &value)
        result = _ng_rc
        raise_error('pybladerf_config_gpio_read()', result)
        return value

    def pybladerf_config_gpio_write(self, value) -> None:
        """Write the FPGA configuration GPIO register without RF event dispatch.

        This low-level access is useful for diagnostics that must change the
        FPGA RX source while preserving the current stream epoch. Normal
        applications should use the typed RX mux API instead.
        """
        cdef int _ng_rc
        cdef uint32_t _ng_a1
        value = self.__validate_uint32(value, 'value')
        _ng_a1 = <uint32_t>value
        with nogil:
            _ng_rc = cbladerf.bladerf_config_gpio_write_raw(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        raise_error('pybladerf_config_gpio_write()', result)

    def pybladerf_get_rffe_control(self) -> int:
        """Read the RFFE control register (FPGA, not RFIC).

        Carries the RF front-end state that no RFIC register reflects:
        SPDT switch positions, per-channel enables, and the direction
        ENABLE/TXNRX bits. Needed to tell a switch left in its shutdown
        position from an RFIC problem -- every RFIC register can read
        back correct while the signal is routed nowhere.
        """
        cdef int _ng_rc
        cdef uint32_t value
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rffe_control(self.__bladerf_device, &value)
        result = _ng_rc
        raise_error('pybladerf_get_rffe_control()', result)
        return value

    def pybladerf_get_rx_fpga_iqcor_mask(self) -> int:
        """Read FPGA RX ADC IQ correction enables: RX1 I/Q, then RX2 I/Q."""
        cdef int _ng_rc
        cdef uint8_t mask
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rx_fpga_iqcor_mask(self.__bladerf_device, &mask)
        result = _ng_rc
        raise_error('pybladerf_get_rx_fpga_iqcor_mask()', result)
        return mask

    def pybladerf_set_rx_fpga_iqcor_mask(self, mask) -> None:
        """Set FPGA RX ADC IQ correction enables using a four-bit mask."""
        cdef int _ng_rc
        cdef uint8_t _ng_a1
        mask = self.__validate_uint8(mask, 'mask')
        if mask > 0x0f:
            raise ValueError('mask must be in the range 0..15')
        _ng_a1 = <uint8_t>mask
        with nogil:
            _ng_rc = cbladerf.bladerf_set_rx_fpga_iqcor_mask(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_rx_fpga_iqcor_mask()', result)

    def pybladerf_get_rx_fpga_adc_chan_regs(self, ch) -> tuple:
        """Read FPGA RX ADC channel registers (CNTRL, CNTRL_1 DC filter, CNTRL_2 IQ coefficients, CNTRL_3); ch 0..3 = RX1 I/Q, RX2 I/Q."""
        cdef int _ng_rc
        cdef uint8_t _ng_a1
        cdef uint32_t regs[4]
        ch = self.__validate_uint8(ch, 'ch')
        _ng_a1 = <uint8_t>ch
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rx_fpga_adc_chan_regs(self.__bladerf_device, _ng_a1, regs)
        result = _ng_rc
        raise_error('pybladerf_get_rx_fpga_adc_chan_regs()', result)
        return (regs[0], regs[1], regs[2], regs[3])

    def pybladerf_get_rx_fpga_dcfilt_mask(self) -> int:
        """Read FPGA RX ADC DC-filter enables: RX1 I/Q, then RX2 I/Q."""
        cdef int _ng_rc
        cdef uint8_t mask
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rx_fpga_dcfilt_mask(self.__bladerf_device, &mask)
        result = _ng_rc
        raise_error('pybladerf_get_rx_fpga_dcfilt_mask()', result)
        return mask

    def pybladerf_set_rx_fpga_dcfilt_mask(self, mask) -> None:
        """Set FPGA RX ADC DC-filter enables using a four-bit mask."""
        cdef int _ng_rc
        cdef uint8_t _ng_a1
        mask = self.__validate_uint8(mask, 'mask')
        if mask > 0x0f:
            raise ValueError('mask must be in the range 0..15')
        _ng_a1 = <uint8_t>mask
        with nogil:
            _ng_rc = cbladerf.bladerf_set_rx_fpga_dcfilt_mask(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_rx_fpga_dcfilt_mask()', result)

    def pybladerf_get_rx_fpga_adc_channel_control(self) -> tuple[int, int, int, int]:
        """Read ADC control words in RX1-I, RX1-Q, RX2-I, RX2-Q order."""
        cdef int _ng_rc
        cdef uint32_t values[4]
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rx_fpga_adc_channel_control(self.__bladerf_device, values)
        result = _ng_rc
        raise_error('pybladerf_get_rx_fpga_adc_channel_control()', result)
        return (values[0], values[1], values[2], values[3])

    def pybladerf_set_rx_fpga_adc_enable_mask(self, mask) -> None:
        """Enable FPGA RX ADC outputs with bits RX1-I/Q, then RX2-I/Q."""
        cdef int _ng_rc
        cdef uint8_t _ng_a1
        mask = self.__validate_uint8(mask, 'mask')
        if mask > 0x0f:
            raise ValueError('mask must be in the range 0..15')
        _ng_a1 = <uint8_t>mask
        with nogil:
            _ng_rc = cbladerf.bladerf_set_rx_fpga_adc_enable_mask(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_rx_fpga_adc_enable_mask()', result)

    def pybladerf_set_rfic_register(self, address, value) -> None:
        """Write one RFIC (AD9361) register over SPI."""
        cdef int _ng_rc
        cdef uint16_t _ng_a1
        cdef uint8_t _ng_a2
        address = self.__validate_uint16(address, 'address')
        if address > 0x3FF:
            raise ValueError('address must fit the AD9361 10-bit register map')
        value = self.__validate_uint8(value, 'value')
        _ng_a1 = <uint16_t> address
        _ng_a2 = <uint8_t> value
        with nogil:
            _ng_rc = cbladerf.bladerf_set_rfic_register(self.__bladerf_device, _ng_a1, _ng_a2)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_rfic_register()', result)

    def pybladerf_get_rfic_temperature(self) -> float:
        cdef int _ng_rc
        cdef float value
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rfic_temperature(self.__bladerf_device, &value)
        result = _ng_rc
        raise_error('pybladerf_get_rfic_temperature()', result)
        return value

    def pybladerf_get_rfic_rssi(self, channel) -> tuple[int]:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef int32_t pre_rssi, sym_rssi
        channel = _validate_channel(channel)
        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rfic_rssi(self.__bladerf_device, _ng_a1, &pre_rssi, &sym_rssi)
        result = _ng_rc
        raise_error('pybladerf_get_rfic_rssi()', result)
        return pre_rssi, sym_rssi

    def pybladerf_get_rfic_ctrl_out(self) -> int:
        cdef int _ng_rc
        cdef uint8_t ctrl_out
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rfic_ctrl_out(self.__bladerf_device, &ctrl_out)
        result = _ng_rc
        raise_error('pybladerf_get_rfic_ctrl_out()', result)
        return ctrl_out

    def pybladerf_get_rfic_rx_fir(self) -> pybladerf_rfic_rxfir:
        cdef int _ng_rc
        cdef cbladerf.bladerf_rfic_rxfir rxfir
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rfic_rx_fir(self.__bladerf_device, &rxfir)
        result = _ng_rc
        raise_error('pybladerf_get_rfic_rx_fir()', result)
        return pybladerf_rfic_rxfir(rxfir)

    def pybladerf_set_rfic_rx_fir(self, rxfir: pybladerf_rfic_rxfir) -> None:
        cdef int _ng_rc
        cdef cbladerf.bladerf_rfic_rxfir _ng_a1
        _ng_a1 = rxfir
        with nogil:
            _ng_rc = cbladerf.bladerf_set_rfic_rx_fir(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_rfic_rx_fir()', result)

    def pybladerf_get_rfic_tx_fir(self) -> pybladerf_rfic_txfir:
        cdef int _ng_rc
        cdef cbladerf.bladerf_rfic_txfir txfir
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rfic_tx_fir(self.__bladerf_device, &txfir)
        result = _ng_rc
        raise_error('pybladerf_get_rfic_tx_fir()', result)
        return pybladerf_rfic_txfir(txfir)

    def pybladerf_set_rfic_tx_fir(self, txfir: pybladerf_rfic_txfir) -> None:
        cdef int _ng_rc
        cdef cbladerf.bladerf_rfic_txfir _ng_a1
        _ng_a1 = txfir
        with nogil:
            _ng_rc = cbladerf.bladerf_set_rfic_tx_fir(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        # TX FIR programming can recalculate shared RFIC clock/datapath state,
        # so libbladeRF revokes the RX certificate as part of this operation.
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_rfic_tx_fir()', result)

    def pybladerf_load_gain_calibration(self, channel, cal_file: str) -> None:
        """Load a gain calibration table (CSV or binary) for `channel`."""
        cdef int _ng_rc
        cdef int _ng_a1
        cdef const char * _ng_a2
        path = cal_file.encode('utf-8')
        _ng_a1 = channel
        _ng_a2 = path
        with nogil:
            _ng_rc = cbladerf.bladerf_load_gain_calibration(self.__bladerf_device, _ng_a1, _ng_a2)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_load_gain_calibration()', result)

    def pybladerf_enable_gain_calibration(self, channel, enable: bool) -> None:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef c_bool _ng_a2
        _ng_a1 = channel
        _ng_a2 = enable
        with nogil:
            _ng_rc = cbladerf.bladerf_enable_gain_calibration(self.__bladerf_device, _ng_a1, _ng_a2)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_enable_gain_calibration()', result)

    def pybladerf_get_gain_calibration(self, channel) -> dict:
        """Snapshot of the loaded table (library-owned copy, freed here)."""
        cdef int _ng_rc
        cdef int _ng_a1
        cdef cbladerf.bladerf_gain_cal_tbl tbl
        memset(&tbl, 0, sizeof(tbl))
        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_get_gain_calibration_copy(self.__bladerf_device, _ng_a1, &tbl)
        result = _ng_rc
        raise_error('pybladerf_get_gain_calibration()', result)
        try:
            return {
                'channel': tbl.ch,
                'enabled': bool(tbl.enabled),
                'state': int(tbl.state),
                'start_freq': tbl.start_freq,
                'stop_freq': tbl.stop_freq,
                'gain_target': tbl.gain_target,
                'file_path': tbl.file_path.decode('utf-8') if tbl.file_path != NULL else None,
                'entries': [(tbl.entries[i].freq, tbl.entries[i].gain_corr) for i in range(tbl.n_entries)],
            }
        finally:
            cbladerf.bladerf_free_gain_calibration_copy(&tbl)

    def pybladerf_get_gain_target(self, channel) -> int:
        cdef int _ng_rc
        cdef int _ng_a1
        cdef int gain_target
        _ng_a1 = channel
        with nogil:
            _ng_rc = cbladerf.bladerf_get_gain_target(self.__bladerf_device, _ng_a1, &gain_target)
        result = _ng_rc
        raise_error('pybladerf_get_gain_target()', result)
        return gain_target

    def pybladerf_set_rx_spatial_fir(self, coef) -> None:
        """Load a Q2.14 2x2 complex 5-tap bank; coef[out][in][tap][re/im], int16 (2,2,5,2)."""
        if not isinstance(coef, np.ndarray) or coef.dtype != np.int16:
            raise ValueError('coef must be a numpy int16 array')
        if coef.shape != (2, 2, 5, 2):
            raise ValueError(f'coef must have shape (2, 2, 5, 2), got {coef.shape}')
        cdef int16_t[2][2][5][2] bank
        cdef const int16_t[:, :, :, ::1] view = np.ascontiguousarray(coef)
        cdef int i, j, k, c
        for i in range(2):
            for j in range(2):
                for k in range(5):
                    for c in range(2):
                        bank[i][j][k][c] = view[i, j, k, c]
        cdef int _ng_rc
        with nogil:
            _ng_rc = cbladerf.bladerf_set_rx_spatial_fir(self.__bladerf_device, bank)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_rx_spatial_fir()', result)

    def pybladerf_get_rx_spatial_fir(self) -> tuple[np.ndarray, dict]:
        """Active bank (int16 (2,2,5,2)) and status dict."""
        cdef int16_t[2][2][5][2] bank
        cdef cbladerf.bladerf_rx_spatial_fir_status st
        cdef int i, j, k, c
        memset(&st, 0, sizeof(st))
        memset(bank, 0, sizeof(bank))
        cdef int _ng_rc
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rx_spatial_fir(self.__bladerf_device, bank, &st)
        result = _ng_rc
        raise_error('pybladerf_get_rx_spatial_fir()', result)
        out = np.zeros((2, 2, 5, 2), dtype=np.int16)
        for i in range(2):
            for j in range(2):
                for k in range(5):
                    for c in range(2):
                        out[i, j, k, c] = bank[i][j][k][c]
        return out, _rx_spatial_fir_status_dict(&st)

    def pybladerf_reset_rx_spatial_fir(self) -> None:
        """Force the RX spatial FIR to identity (pass-through)."""
        cdef int _ng_rc
        with nogil:
            _ng_rc = cbladerf.bladerf_reset_rx_spatial_fir(self.__bladerf_device)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_reset_rx_spatial_fir()', result)

    def pybladerf_get_rx_spatial_fir_status(self) -> dict:
        cdef cbladerf.bladerf_rx_spatial_fir_status st
        memset(&st, 0, sizeof(st))
        cdef int _ng_rc
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rx_spatial_fir_status(self.__bladerf_device, &st)
        result = _ng_rc
        raise_error('pybladerf_get_rx_spatial_fir_status()', result)
        return _rx_spatial_fir_status_dict(&st)

    def pybladerf_get_pll_lock_state(self) -> bool:
        cdef int _ng_rc
        cdef c_bool locked
        with nogil:
            _ng_rc = cbladerf.bladerf_get_pll_lock_state(self.__bladerf_device, &locked)
        result = _ng_rc
        raise_error('pybladerf_get_pll_lock_state()', result)
        return locked

    def pybladerf_get_pll_enable(self) -> bool:
        cdef int _ng_rc
        cdef c_bool enabled
        with nogil:
            _ng_rc = cbladerf.bladerf_get_pll_enable(self.__bladerf_device, &enabled)
        result = _ng_rc
        raise_error('pybladerf_get_pll_enable()', result)
        return enabled

    def pybladerf_set_pll_enable(self, enable: bool) -> None:
        cdef int _ng_rc
        cdef c_bool _ng_a1
        _ng_a1 = enable
        with nogil:
            _ng_rc = cbladerf.bladerf_set_pll_enable(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_pll_enable()', result)

    def pybladerf_get_pll_refclk_range(self) -> pybladerf_range:
        cdef int _ng_rc
        cdef const cbladerf.bladerf_range ** _ng_a1
        pll_refclk_range = pybladerf_range()
        _ng_a1 = pll_refclk_range.get_double_ptr()
        with nogil:
            _ng_rc = cbladerf.bladerf_get_pll_refclk_range(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        raise_error('pybladerf_get_pll_refclk_range()', result)
        return pll_refclk_range

    def pybladerf_get_pll_refclk(self) -> int:
        cdef int _ng_rc
        cdef uint64_t frequency
        with nogil:
            _ng_rc = cbladerf.bladerf_get_pll_refclk(self.__bladerf_device, &frequency)
        result = _ng_rc
        raise_error('pybladerf_get_pll_refclk()', result)
        return frequency

    def pybladerf_set_pll_refclk(self, frequency: int) -> None:
        cdef int _ng_rc
        cdef uint64_t _ng_a1
        frequency = self.__validate_uint64(frequency, 'frequency', True)
        _ng_a1 = <uint64_t> frequency
        with nogil:
            _ng_rc = cbladerf.bladerf_set_pll_refclk(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_pll_refclk()', result)

    def pybladerf_get_pll_register(self, address) -> int:
        cdef int _ng_rc
        cdef uint8_t _ng_a1
        cdef uint32_t value
        address = self.__validate_uint8(address, 'address')
        if address > 3:
            raise ValueError('ADF400x register address must be in [0, 3]')
        _ng_a1 = <uint8_t> address
        with nogil:
            _ng_rc = cbladerf.bladerf_get_pll_register(self.__bladerf_device, _ng_a1, &value)
        result = _ng_rc
        raise_error('pybladerf_get_pll_register()', result)
        return value

    def pybladerf_set_pll_register(self, address, value) -> None:
        cdef int _ng_rc
        cdef uint8_t _ng_a1
        cdef uint32_t _ng_a2
        address = self.__validate_uint8(address, 'address')
        if address > 3:
            raise ValueError('ADF400x register address must be in [0, 3]')
        value = self.__validate_uint32(value, 'value')
        _ng_a1 = <uint8_t> address
        _ng_a2 = <uint32_t> value
        with nogil:
            _ng_rc = cbladerf.bladerf_set_pll_register(self.__bladerf_device, _ng_a1, _ng_a2)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_pll_register()', result)

    def pybladerf_get_power_source(self) -> pybladerf_power_sources:
        cdef int _ng_rc
        cdef cbladerf.bladerf_power_sources value
        with nogil:
            _ng_rc = cbladerf.bladerf_get_power_source(self.__bladerf_device, &value)
        result = _ng_rc
        raise_error('pybladerf_get_power_source()', result)
        return pybladerf_power_sources(value)

    def pybladerf_get_clock_select(self) -> pybladerf_clock_select:
        cdef int _ng_rc
        cdef cbladerf.bladerf_clock_select sel
        with nogil:
            _ng_rc = cbladerf.bladerf_get_clock_select(self.__bladerf_device, &sel)
        result = _ng_rc
        raise_error('pybladerf_get_clock_select()', result)
        return pybladerf_clock_select(sel)

    def pybladerf_set_clock_select(self, sel: pybladerf_clock_select) -> None:
        cdef int _ng_rc
        cdef cbladerf.bladerf_clock_select _ng_a1
        sel = _reject_boolean_enum(sel, 'sel')
        _ng_a1 = sel
        with nogil:
            _ng_rc = cbladerf.bladerf_set_clock_select(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        self.pybladerf_dispatch_rf_events()
        raise_error('pybladerf_set_clock_select()', result)

    def pybladerf_get_clock_output(self) -> bool:
        cdef int _ng_rc
        cdef c_bool state
        with nogil:
            _ng_rc = cbladerf.bladerf_get_clock_output(self.__bladerf_device, &state)
        result = _ng_rc
        raise_error('pybladerf_get_clock_output()', result)
        return state

    def pybladerf_set_clock_output(self, enable: bool) -> None:
        cdef int _ng_rc
        cdef int _ng_a1
        _ng_a1 = enable
        with nogil:
            _ng_rc = cbladerf.bladerf_set_clock_output(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        raise_error('pybladerf_set_clock_output()', result)

    def pybladerf_get_pmic_register(self, reg: pybladerf_pmic_register) -> int | float:
        cdef int _ng_rc
        cdef cbladerf.bladerf_pmic_register _ng_a1
        cdef void * _ng_a2
        cdef cbladerf.bladerf_pmic_register _ng_a3
        cdef void * _ng_a4
        cdef uint16_t i_val
        cdef float f_val
        reg = _reject_boolean_enum(reg, 'reg')
        if reg in (pybladerf_pmic_register.PYBLADERF_PMIC_CONFIGURATION, pybladerf_pmic_register.PYBLADERF_PMIC_CALIBRATION):
            _ng_a1 = reg
            _ng_a2 = <void*> &i_val
            with nogil:
                _ng_rc = cbladerf.bladerf_get_pmic_register(self.__bladerf_device, _ng_a1, _ng_a2)
            result = _ng_rc
            raise_error('pybladerf_get_pmic_register()', result)
            return i_val
        else:
            _ng_a3 = reg
            _ng_a4 = <void*> &f_val
            with nogil:
                _ng_rc = cbladerf.bladerf_get_pmic_register(self.__bladerf_device, _ng_a3, _ng_a4)
            result = _ng_rc
            raise_error('pybladerf_get_pmic_register()', result)
            return f_val

    def pybladerf_get_rf_switch_config(self) -> pybladerf_rf_switch_config:
        cdef int _ng_rc
        cdef cbladerf.bladerf_rf_switch_config * _ng_a1
        cdef pybladerf_rf_switch_config config = pybladerf_rf_switch_config()
        _ng_a1 = config.get_ptr()
        with nogil:
            _ng_rc = cbladerf.bladerf_get_rf_switch_config(self.__bladerf_device, _ng_a1)
        result = _ng_rc
        raise_error('pybladerf_get_rf_switch_config()', result)
        return config

    def pybladerf_get_nios_ram_usage(self) -> dict:
        '''NIOS stack/heap bytes used since the last FPGA load (bladeRF 2).

        untouched + heap + stack == region. untouched is the margin the
        firmware has never written; heap is its peak (the allocator never
        returns memory); stack is the deepest written stack.
        '''
        cdef int _ng_rc
        cdef cbladerf.bladerf_nios_ram_usage usage
        with nogil:
            _ng_rc = cbladerf.bladerf_get_nios_ram_usage(self.__bladerf_device, &usage)
        result = _ng_rc
        raise_error('pybladerf_get_nios_ram_usage()', result)
        return {
            'untouched': usage.untouched,
            'heap': usage.heap,
            'stack': usage.stack,
            'region': usage.region,
        }

    def pybladerf_get_fpga_image_path(self) -> str:
        '''Path of the FPGA image bladerf_open() loads into an unconfigured
        FPGA (first hostedx<size>.rbf in the libbladeRF search path).

        Works on a handle opened with BLADERF_FORCE_NO_FPGA_PRESENT set.
        Raises PYBLADERF_ERR_NO_FILE when no image is found.
        '''
        cdef int _ng_rc
        cdef char _ng_path[4096]
        with nogil:
            _ng_rc = cbladerf.bladerf_get_fpga_image_path(
                self.__bladerf_device, _ng_path, sizeof(_ng_path))
        result = _ng_rc
        raise_error('pybladerf_get_fpga_image_path()', result)
        return _ng_path.decode('utf-8')

    def pybladerf_get_nios_i2c_diag(self) -> dict:
        '''NIOS I2C controller state and last failure (bladeRF 2 xA4).

        Raw 32-bit words; layouts are documented with
        NIOS_PKT_8x32_TARGET_I2C_DIAG in libbladeRF's nios_pkt_8x32.h.
        '''
        cdef int _ng_rc
        cdef cbladerf.bladerf_nios_i2c_diag diag
        with nogil:
            _ng_rc = cbladerf.bladerf_get_nios_i2c_diag(self.__bladerf_device, &diag)
        result = _ng_rc
        raise_error('pybladerf_get_nios_i2c_diag()', result)
        return {
            'regs': diag.regs,
            'core': diag.core,
            'failure': diag.failure,
            'failures': diag.failures,
            'recovery': diag.recovery,
        }

    # ---- new function ---- #
    def pybladerf_enable_tx_block_complete_callback(self) -> None:
        global global_callbacks

        if self.__bladerf_device is not NULL:
            global_callbacks[<size_t> self.__bladerf_device]['tx_complete_enabled'] = True
            return

        raise RuntimeError(f'pybladerf_enable_tx_block_complete_callback() failed: Device not initialized!')

    # ---- python callbacks setters ---- #
    def set_rx_callback(self, rx_callback_function: Callable[[Self, pybladerf_stream, np.ndarray[Any, Any], int], int]) -> None:
        """Install an async RX consumer; callback exceptions fail with BLADERF_ERR_CALLBACK."""
        global global_callbacks

        if self.__bladerf_device is not NULL:
            global_callbacks[<size_t> self.__bladerf_device]['__rx_callback'] = rx_callback_function
            global_callbacks[<size_t> self.__bladerf_device]['__rx_callback_with_metadata'] = None
            return

        raise RuntimeError(f'set_rx_callback() failed: Device not initialized!')

    def set_rx_callback_with_metadata(self, rx_callback_function) -> None:
        """Install an RX callback receiving metadata as arg 5; exceptions fail the stream."""
        global global_callbacks

        if self.__bladerf_device is not NULL:
            global_callbacks[<size_t> self.__bladerf_device]['__rx_callback'] = None
            global_callbacks[<size_t> self.__bladerf_device]['__rx_callback_with_metadata'] = rx_callback_function
            return

        raise RuntimeError('set_rx_callback_with_metadata() failed: Device not initialized!')

    def set_tx_callback(self, tx_callback_function: Callable[[Self, pybladerf_stream, np.ndarray[Any, Any], int, int], int]) -> None:
        """Install an async TX producer.

        The callback may lower ``valid_num_samples`` to send a valid prefix;
        the remaining samples in that fixed-size transfer are transmitted as
        zeros. Return 1 to submit no data, or another nonzero value to stop.
        Exceptions and invalid ``valid_num_samples`` values fail the stream
        with ``BLADERF_ERR_CALLBACK``. Return 1 to submit no data and be called
        again; another nonzero return requests a clean stop.
        """
        global global_callbacks

        if self.__bladerf_device is not NULL:
            global_callbacks[<size_t> self.__bladerf_device]['__tx_callback'] = tx_callback_function
            return

        raise RuntimeError(f'set_tx_callback() failed: Device not initialized!')

    def set_tx_complete_callback(self, tx_complete_callback_function: Callable[[Self, pybladerf_stream, np.ndarray[Any, Any], int], None]) -> None:
        global global_callbacks

        if self.__bladerf_device is not NULL:
            global_callbacks[<size_t> self.__bladerf_device]['__tx_complete_callback'] = tx_complete_callback_function
            return

        raise RuntimeError(f'set_tx_complete_callback() failed: Device not initialized!')

def pybladerf_open() -> PyBladerfDevice | None:
    cdef PyBladerfDevice pybladerf_device = PyBladerfDevice()

    cdef int _ng_rc
    cdef cbladerf.bladerf ** _ng_a1
    cdef cbladerf.bladerf_devinfo * _ng_a2
    cdef cbladerf.bladerf ** _ng_a3
    IF ANDROID:
        result = -7
        bladerf_device_list = get_bladerf_device_list(1)
        if len(bladerf_device_list):
            devinfo = pybladerf_devinfo(backend=pybladerf_backend.PYBLADERF_BACKEND_LIBUSB, instance=bladerf_device_list[0][0])
            _ng_a1 = pybladerf_device.get_double_ptr()
            _ng_a2 = devinfo.get_ptr()
            with nogil:
                _ng_rc = cbladerf.bladerf_open_with_devinfo(_ng_a1, _ng_a2)
            result = _ng_rc
    ELSE:
        _ng_a3 = pybladerf_device.get_double_ptr()
        with nogil:
            _ng_rc = cbladerf.bladerf_open(_ng_a3, NULL)
        result = _ng_rc

    raise_error('pybladerf_open()', result)
    pybladerf_device._setup_device()
    return pybladerf_device

def pybladerf_open_by_serial(desired_serial_number: str) -> PyBladerfDevice | None:
    if desired_serial_number in (None, ''):
        return pybladerf_open()

    cdef PyBladerfDevice pybladerf_device = PyBladerfDevice()
    cdef int _ng_rc
    cdef cbladerf.bladerf ** _ng_a1
    cdef cbladerf.bladerf_devinfo * _ng_a2
    cdef cbladerf.bladerf ** _ng_a3
    cdef const char * _ng_a4
    IF ANDROID:
        result = -7
        bladerf_device_list = get_bladerf_device_list(1)
        if len(bladerf_device_list):
            for file_descriptor, serial_number, manufacturer, product in bladerf_device_list:
                if serial_number == desired_serial_number:
                    devinfo = pybladerf_devinfo(backend=pybladerf_backend.PYBLADERF_BACKEND_LIBUSB, instance=file_descriptor)
                    _ng_a1 = pybladerf_device.get_double_ptr()
                    _ng_a2 = devinfo.get_ptr()
                    with nogil:
                        _ng_rc = cbladerf.bladerf_open_with_devinfo(_ng_a1, _ng_a2)
                    result = _ng_rc
    ELSE:
        device_identifier = f'*:serial={desired_serial_number}'
        _ng_a3 = pybladerf_device.get_double_ptr()
        _ng_b4 = device_identifier.encode('utf-8')
        _ng_a4 = _ng_b4
        with nogil:
            _ng_rc = cbladerf.bladerf_open(_ng_a3, _ng_a4)
        result = _ng_rc

    raise_error('pybladerf_open_by_serial()', result)
    pybladerf_device._setup_device()
    return pybladerf_device

def pybladerf_open_with_devinfo(devinfo: pybladerf_devinfo) -> PyBladerfDevice | None:
    cdef int _ng_rc
    cdef cbladerf.bladerf ** _ng_a1
    cdef cbladerf.bladerf_devinfo * _ng_a2
    IF ANDROID:
        if devinfo.serial != 'ANY':
            devinfo.usb_addr = 255
            devinfo.usb_bus = 255
            devinfo.backend = pybladerf_backend.PYBLADERF_BACKEND_LIBUSB

            return pybladerf_open_by_serial(devinfo.serial)
        else:
            return pybladerf_open()

    ELSE:
        cdef PyBladerfDevice pybladerf_device = PyBladerfDevice()
        _ng_a1 = pybladerf_device.get_double_ptr()
        _ng_a2 = devinfo.get_ptr()
        with nogil:
            _ng_rc = cbladerf.bladerf_open_with_devinfo(_ng_a1, _ng_a2)
        result = _ng_rc

        raise_error('pybladerf_open_with_devinfo()', result)
        pybladerf_device._setup_device()
        return pybladerf_device

def pybladerf_get_devinfo_from_str(devstr: str) -> pybladerf_devinfo:
    cdef pybladerf_devinfo info = pybladerf_devinfo()
    result = cbladerf.bladerf_get_devinfo_from_str(devstr.encode('utf-8'), info.get_ptr())
    raise_error('pybladerf_get_devinfo_from_str()', result)
    return info

def pybladerf_devinfo_matches(a: pybladerf_devinfo, b: pybladerf_devinfo) -> bool:
    return cbladerf.bladerf_devinfo_matches(a.get_ptr(), b.get_ptr())

def pybladerf_devstr_matches(dev_str: str, info: pybladerf_devinfo) -> bool:
    return cbladerf.bladerf_devstr_matches(dev_str.encode('utf-8'), info.get_ptr())

def pybladerf_set_usb_reset_on_open(enabled: bool) -> None:
    cbladerf.bladerf_set_usb_reset_on_open(enabled)

def pybladerf_log_set_verbosity(level: pybladerf_log_level) -> None:
    level = _reject_boolean_enum(level, 'level')
    cbladerf.bladerf_log_set_verbosity(level)

def pybladerf_library_version() -> pybladerf_version:
    cdef pybladerf_version version = pybladerf_version()
    cbladerf.bladerf_library_version(version.get_ptr())
    return version

def python_bladerf_library_version() -> pybladerf_version:
    major, minor, patch = __version__.split('.')
    cdef pybladerf_version version = pybladerf_version(
        int(major),
        int(minor),
        int(patch),
        ''
    )
    return version
