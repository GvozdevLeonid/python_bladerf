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
from libcpp cimport bool as c_bool
from libc.stdint cimport uint64_t
from . cimport cbladerf

cdef struct pybladerf_async_data:
    void* pystream

    int bytes_per_sample

    c_bool tx_complete

# ---- STRUCT ---- #
cdef class pybladerf_devinfo:
    cdef cbladerf.bladerf_devinfo *__bladerf_devinfo

    cdef cbladerf.bladerf_devinfo *get_ptr(self)

    cdef cbladerf.bladerf_devinfo **get_double_ptr(self)

cdef class pybladerf_version:
    cdef cbladerf.bladerf_version *__bladerf_version
    cdef object __describe_bytes

    cdef cbladerf.bladerf_version *get_ptr(self)

    cdef cbladerf.bladerf_version **get_double_ptr(self)

cdef class pybladerf_trigger:
    cdef cbladerf.bladerf_trigger *__bladerf_trigger

    cdef cbladerf.bladerf_trigger *get_ptr(self)

    cdef cbladerf.bladerf_trigger **get_double_ptr(self)

cdef class pybladerf_quick_tune:
    cdef cbladerf.bladerf_quick_tune *__bladerf_quick_tune

    cdef cbladerf.bladerf_quick_tune *get_ptr(self)

    cdef cbladerf.bladerf_quick_tune **get_double_ptr(self)

cdef class pybladerf_metadata:
    cdef cbladerf.bladerf_metadata *__bladerf_metadata

    cdef cbladerf.bladerf_metadata *get_ptr(self)

    cdef cbladerf.bladerf_metadata **get_double_ptr(self)

cdef class pybladerf_rf_switch_config:
    cdef cbladerf.bladerf_rf_switch_config *__bladerf_rf_switch_config

    cdef cbladerf.bladerf_rf_switch_config *get_ptr(self)

    cdef cbladerf.bladerf_rf_switch_config **get_double_ptr(self)

# ---- READONLY STRUCT ---- #
cdef class pybladerf_range:
    cdef const cbladerf.bladerf_range *__bladerf_range

    cdef const cbladerf.bladerf_range *get_ptr(self)

    cdef const cbladerf.bladerf_range **get_double_ptr(self)

cdef class pybladerf_stream:
    cdef cbladerf.bladerf_stream *__bladerf_stream
    cdef int idx

    cdef pybladerf_async_data get_async_data(self)

    cdef void *get_next_buffer_ptr(self)

    cdef cbladerf.bladerf_stream *get_ptr(self)

    cdef cbladerf.bladerf_stream **get_double_ptr(self)

# ---- WRAPPER ---- #
cdef class PyBladerfDevice:
    cdef object __weakref__
    cdef cbladerf.bladerf *__bladerf_device
    cdef public str serialno
    # Last sync_config() arguments per direction, so the stream can be
    # restored after libbladeRF tears it down on enable_module(False).
    cdef dict __sync_config
    cdef set __sync_torn_down
    cdef bint __auto_reconfig
    cdef list __rf_event_callbacks
    cdef object __rf_event_callback_errors
    cdef list __async_streams
    cdef unsigned int __stream_creations_active
    cdef uint64_t __rf_event_cursor
    cdef bint __rf_event_dispatching
    cdef bint __rf_event_dispatch_pending
    cdef bint __rx_data_withheld
    cdef bint __rx_delivery_revoked
    cdef object __rx_delivery_revoked_reason
    cdef object __rx_delivery_epoch
    cdef bint __rx_dispatch_rejected_iq
    cdef bint __rx_event_dispatch_deferred
    cdef object __rf_event_dispatch_lock
    cdef object __rf_event_lifecycle_lock
    cdef object __rf_event_dispatch_thread_id
    cdef object __rx_data_delivery_thread_id
    cdef bint __rf_event_closing
    cdef object __rf_event_poll_stop
    cdef object __rf_event_poll_thread
    cdef set __stream_callback_thread_ids

    cdef cbladerf.bladerf *get_ptr(self)

    cdef cbladerf.bladerf **get_double_ptr(self)

    cdef cbladerf.bladerf_backendinfo pybladerf_get_backendinfo(self)

    cdef void _setup_device(self)
