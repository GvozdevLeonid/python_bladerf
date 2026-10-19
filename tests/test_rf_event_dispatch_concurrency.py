"""sync_rx completion vs. an RF event batch delivered on another thread.

The native event read releases the GIL, so the poller can be inside a batch
(and inside a subscriber) exactly when a reader returns from sync_rx. The
reader must wait for that batch and decide on its outcome, not fail with
"RF events pending". No hardware: a Python subclass replaces the native
event read, and only a designated thread is shown the injected events so the
background poller cannot take the batch.
"""
import threading

import numpy as np
import pytest

from python_bladerf.pylibbladerf.pybladerf import PyBladerfDevice

JOIN_S = 5.0


def _event(name):
    return {'event_name': name, 'event_type': 1, 'transaction_id': 0,
            'epoch_id': 0, 'flags': 0, 'error_code': 0}


class FakeEventsDevice(PyBladerfDevice):
    def __init__(self):
        super().__init__()
        self.events_lock = threading.Lock()
        self.queued = []
        self.sequence = 0
        self.delivering_thread = None

    def pybladerf_rf_events_since(self, after_sequence=None):
        with self.events_lock:
            events = []
            if threading.get_ident() == self.delivering_thread:
                events, self.queued = self.queued, []
                self.sequence += len(events)
            return {'events': events, 'next_sequence': self.sequence,
                    'history_complete': True, 'incomplete_reason': None}


def _start_slow_batch(device, event_name, on_event=None):
    """Run one dispatch on a new thread whose subscriber blocks mid-batch."""
    in_callback = threading.Event()
    release = threading.Event()
    outcome = {}

    def callback(event):
        if event['event_name'] != event_name:
            return
        in_callback.set()
        if on_event is not None:
            outcome['reentry'] = on_event()
        assert release.wait(JOIN_S)

    device.pybladerf_add_rf_event_callback(callback)

    def dispatcher():
        device.delivering_thread = threading.get_ident()
        with device.events_lock:
            device.queued.append(_event(event_name))
        outcome['dispatched'] = device.pybladerf_dispatch_rf_events()

    thread = threading.Thread(target=dispatcher)
    thread.start()
    assert in_callback.wait(JOIN_S)
    return thread, release, outcome


def _reader(device, samples):
    outcome = {}
    done = threading.Event()

    def run():
        try:
            device._complete_sync_rx(0, samples, samples.size // 2)
            outcome['error'] = None
        except Exception as exc:
            outcome['error'] = exc
        done.set()

    thread = threading.Thread(target=run)
    thread.start()
    return thread, done, outcome


@pytest.mark.parametrize('event_name, revoked', [
    ('rx_data_invalidated', True),
    ('rx_adc_clipping', False),
])
def test_reader_waits_for_concurrent_batch_then_decides(event_name, revoked):
    device = FakeEventsDevice()
    dispatcher, release, dispatch_outcome = _start_slow_batch(
        device, event_name)
    samples = np.full(8, 7, dtype=np.int16)
    reader, done, read_outcome = _reader(device, samples)

    # The batch is still being delivered: the reader may not decide yet.
    assert not done.wait(0.2)
    release.set()
    reader.join(JOIN_S)
    dispatcher.join(JOIN_S)
    assert not reader.is_alive() and not dispatcher.is_alive()

    # The reader's arrival must not mark the other thread's batch pending.
    assert dispatch_outcome['dispatched'] is True
    if revoked:
        assert 'RX delivery revoked' in str(read_outcome['error'])
        assert not samples.any()
    else:
        assert read_outcome['error'] is None
        assert (samples == 7).all()


def test_nonwaiting_dispatch_does_not_queue_or_taint_concurrent_batch():
    device = FakeEventsDevice()
    dispatcher, release, dispatch_outcome = _start_slow_batch(
        device, 'rx_adc_clipping')
    # A commit path holding its own validity lock must return at once.
    assert device.pybladerf_dispatch_rf_events() is False
    release.set()
    dispatcher.join(JOIN_S)
    assert not dispatcher.is_alive()
    assert dispatch_outcome['dispatched'] is True


def test_sync_rx_from_event_callback_reports_pending_without_waiting():
    device = FakeEventsDevice()
    samples = np.full(8, 7, dtype=np.int16)

    def reenter():
        try:
            device._complete_sync_rx(0, samples, 4)
        except Exception as exc:
            return str(exc)
        return None

    dispatcher, release, outcome = _start_slow_batch(
        device, 'rx_adc_clipping', on_event=reenter)
    release.set()
    dispatcher.join(JOIN_S)
    assert not dispatcher.is_alive()
    assert 'RF events pending' in outcome['reentry']
    assert not samples.any()
