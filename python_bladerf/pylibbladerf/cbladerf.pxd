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
from libc.stdint cimport *

cdef extern from 'bladerf_stream.h' nogil:
    ctypedef enum bladerf_stream_state:
        STREAM_IDLE,
        STREAM_RUNNING,
        STREAM_SHUTTING_DOWN,
        STREAM_DONE

    cdef struct bladerf_stream:
        bladerf *dev
        bladerf_channel_layout layout
        bladerf_format format
        unsigned int transfer_timeout
        void *user_data
        size_t samples_per_buffer
        size_t num_buffers
        void **buffers

        int error_code
        bladerf_stream_state state

cdef extern from 'libbladeRF.h' nogil:

    const int BLADERF_ERR_UNEXPECTED
    const int BLADERF_ERR_MEM
    const int BLADERF_ERR_WOULD_BLOCK
    const int BLADERF_ERR_CALLBACK
    const int BLADERF_ERR_ABORTED
    const int BLADERF_ERR_RX_HOST_STARVED

    cdef struct bladerf:
        pass

    ctypedef enum bladerf_backend:
        BLADERF_BACKEND_ANY
        BLADERF_BACKEND_LINUX
        BLADERF_BACKEND_LIBUSB
        BLADERF_BACKEND_CYPRESS
        BLADERF_BACKEND_DUMMY

    const int BLADERF_DESCRIPTION_LENGTH
    const int BLADERF_SERIAL_LENGTH

    cdef struct bladerf_devinfo:
        bladerf_backend backend
        char serial[BLADERF_SERIAL_LENGTH]
        uint8_t usb_bus
        uint8_t usb_addr
        unsigned int instance
        char manufacturer[BLADERF_DESCRIPTION_LENGTH]
        char product[BLADERF_DESCRIPTION_LENGTH]

    cdef struct bladerf_backendinfo:
        int handle_count
        void *handle
        int lock_count
        void *lock

    int bladerf_open(bladerf **device, const char *device_identifier)

    void bladerf_close(bladerf *device)

    int bladerf_open_with_devinfo(bladerf **device, bladerf_devinfo *devinfo)

    int bladerf_get_device_list(bladerf_devinfo **devices)

    void bladerf_free_device_list(bladerf_devinfo *devices)

    int bladerf_get_devinfo(bladerf *dev, bladerf_devinfo *info)

    int bladerf_get_backendinfo(bladerf *dev, bladerf_backendinfo *info)

    int bladerf_get_devinfo_from_str(char *devstr, bladerf_devinfo *info)

    c_bool bladerf_devinfo_matches(const bladerf_devinfo *a, const bladerf_devinfo *b)

    c_bool bladerf_devstr_matches(const char *dev_str, bladerf_devinfo *info)

    const char *bladerf_backend_str(bladerf_backend backend)

    void bladerf_set_usb_reset_on_open(c_bool enabled)

    cdef struct bladerf_range:
        int64_t min
        int64_t max
        int64_t step
        float scale

    cdef struct bladerf_serial:
        char serial[BLADERF_SERIAL_LENGTH]

    cdef struct bladerf_version:
        uint16_t major
        uint16_t minor
        uint16_t patch
        const char *describe

    ctypedef enum bladerf_fpga_size:
        BLADERF_FPGA_UNKNOWN
        BLADERF_FPGA_40KLE
        BLADERF_FPGA_115KLE
        BLADERF_FPGA_A4
        BLADERF_FPGA_A5
        BLADERF_FPGA_A9

    ctypedef enum bladerf_dev_speed:
        BLADERF_DEVICE_SPEED_UNKNOWN
        BLADERF_DEVICE_SPEED_HIGH
        BLADERF_DEVICE_SPEED_SUPER

    ctypedef enum bladerf_fpga_source:
        BLADERF_FPGA_SOURCE_UNKNOWN
        BLADERF_FPGA_SOURCE_FLASH
        BLADERF_FPGA_SOURCE_HOST

    int bladerf_get_serial_struct(bladerf *dev, bladerf_serial *serial)

    int bladerf_get_fpga_size(bladerf *dev, bladerf_fpga_size *size)

    int bladerf_get_fpga_bytes(bladerf *dev, size_t *size)

    int bladerf_get_flash_size(bladerf *dev, uint32_t *size, c_bool *is_guess)

    int bladerf_fw_version(bladerf *dev, bladerf_version *version)

    int bladerf_is_fpga_configured(bladerf *dev)

    int bladerf_fpga_version(bladerf *dev, bladerf_version *version)

    int bladerf_get_fpga_source(bladerf *dev, bladerf_fpga_source *source)

    bladerf_dev_speed bladerf_device_speed(bladerf *dev)

    const char* bladerf_get_board_name(bladerf *dev)

    ctypedef enum bladerf_direction:
        BLADERF_RX
        BLADERF_TX

    ctypedef enum bladerf_channel_layout:
        BLADERF_RX_X1
        BLADERF_TX_X1
        BLADERF_RX_X2
        BLADERF_TX_X2

    size_t bladerf_get_channel_count(bladerf *dev, bladerf_direction dir)

    ctypedef enum bladerf_gain_mode:
        BLADERF_GAIN_DEFAULT
        BLADERF_GAIN_MGC
        BLADERF_GAIN_FASTATTACK_AGC
        BLADERF_GAIN_SLOWATTACK_AGC
        BLADERF_GAIN_HYBRID_AGC

    cdef struct bladerf_gain_modes:
        const char *name
        bladerf_gain_mode mode

    int bladerf_set_gain(bladerf *dev, int ch, int gain)

    int bladerf_get_gain(bladerf *dev, int ch, int *gain)

    int bladerf_set_gain_mode(bladerf *dev, int ch, bladerf_gain_mode mode)

    int bladerf_get_gain_mode(bladerf *dev, int ch, bladerf_gain_mode *mode)

    int bladerf_get_gain_modes(bladerf *dev, int ch, const bladerf_gain_modes **modes)

    int bladerf_get_gain_range(bladerf *dev, int ch, const bladerf_range **range)

    int bladerf_set_gain_stage(bladerf *dev, int ch, const char *stage, int gain)

    int bladerf_get_gain_stage(bladerf *dev, int ch, const char *stage, int *gain)

    int bladerf_get_gain_stage_range(bladerf *dev, int ch, const char *stage, const bladerf_range **range)

    int bladerf_get_gain_stages(bladerf *dev, int ch, const char **stages, size_t count)

    cdef struct bladerf_rational_rate:
        uint64_t integer
        uint64_t num
        uint64_t den

    int bladerf_set_sample_rate(bladerf *dev, int ch, unsigned int rate, unsigned int *actual)

    int bladerf_set_rational_sample_rate(bladerf *dev, int ch, bladerf_rational_rate *rate, bladerf_rational_rate *actual)

    int bladerf_get_sample_rate(bladerf *dev, int ch, unsigned int *rate)

    int bladerf_get_sample_rate_range(bladerf *dev, int ch, const bladerf_range **range)

    int bladerf_get_rational_sample_rate(bladerf *dev, int ch, bladerf_rational_rate *rate)

    int bladerf_set_bandwidth(bladerf *dev, int ch, unsigned int bandwidth, unsigned int *actual)

    int bladerf_get_bandwidth(bladerf *dev, int ch, unsigned int *bandwidth)

    int bladerf_get_bandwidth_range(bladerf *dev, int ch, const bladerf_range **range)

    int bladerf_select_band(bladerf *dev, int ch, uint64_t frequency)

    int bladerf_set_frequency(bladerf *dev, int ch, uint64_t frequency)

    int bladerf_get_frequency(bladerf *dev, int ch, uint64_t *frequency)

    int bladerf_get_frequency_range(bladerf *dev, int ch, const bladerf_range **range)

    ctypedef enum bladerf_loopback:
        BLADERF_LB_NONE
        BLADERF_LB_FIRMWARE
        BLADERF_LB_BB_TXLPF_RXVGA2
        BLADERF_LB_BB_TXVGA1_RXVGA2
        BLADERF_LB_BB_TXLPF_RXLPF
        BLADERF_LB_BB_TXVGA1_RXLPF
        BLADERF_LB_RF_LNA1
        BLADERF_LB_RF_LNA2
        BLADERF_LB_RF_LNA3
        BLADERF_LB_RFIC_BIST

    cdef struct bladerf_loopback_modes:
        const char *name
        bladerf_loopback mode

    int bladerf_get_loopback_modes(bladerf *dev, const bladerf_loopback_modes **modes)

    c_bool bladerf_is_loopback_mode_supported(bladerf *dev, bladerf_loopback mode)

    int bladerf_set_loopback(bladerf *dev, bladerf_loopback lb)

    int bladerf_get_loopback(bladerf *dev, bladerf_loopback *lb)

    ctypedef enum bladerf_trigger_role:
        BLADERF_TRIGGER_ROLE_INVALID
        BLADERF_TRIGGER_ROLE_DISABLED
        BLADERF_TRIGGER_ROLE_MASTER
        BLADERF_TRIGGER_ROLE_SLAVE

    ctypedef enum bladerf_trigger_signal:
        BLADERF_TRIGGER_INVALID
        BLADERF_TRIGGER_J71_4
        BLADERF_TRIGGER_J51_1
        BLADERF_TRIGGER_MINI_EXP_1

        BLADERF_TRIGGER_USER_0
        BLADERF_TRIGGER_USER_1
        BLADERF_TRIGGER_USER_2
        BLADERF_TRIGGER_USER_3
        BLADERF_TRIGGER_USER_4
        BLADERF_TRIGGER_USER_5
        BLADERF_TRIGGER_USER_6
        BLADERF_TRIGGER_USER_7

    cdef struct bladerf_trigger:
        int channel
        bladerf_trigger_role role
        bladerf_trigger_signal signal
        uint64_t options

    int bladerf_trigger_init(bladerf *dev, int ch, bladerf_trigger_signal signal, bladerf_trigger *trigger)

    int bladerf_trigger_arm(bladerf *dev, const bladerf_trigger *trigger, c_bool arm, uint64_t resv1, uint64_t resv2)

    int bladerf_trigger_fire(bladerf *dev, const bladerf_trigger *trigger)

    int bladerf_trigger_state(bladerf *dev, const bladerf_trigger *trigger, c_bool *is_armed, c_bool *has_fired, c_bool *fire_requested, uint64_t *resv1, uint64_t *resv2)

    ctypedef enum bladerf_rx_mux:
        BLADERF_RX_MUX_INVALID
        BLADERF_RX_MUX_BASEBAND
        BLADERF_RX_MUX_12BIT_COUNTER
        BLADERF_RX_MUX_32BIT_COUNTER
        BLADERF_RX_MUX_DIGITAL_LOOPBACK

    int bladerf_set_rx_mux(bladerf *dev, bladerf_rx_mux mux)

    int bladerf_get_rx_mux(bladerf *dev, bladerf_rx_mux *mode)

    cdef struct bladerf_quick_tune:
        uint8_t freqsel
        uint8_t vcocap
        uint16_t nint
        uint32_t nfrac
        uint8_t flags
        uint8_t xb_gpio

        uint16_t nios_profile
        uint8_t rffe_profile
        uint8_t port
        uint8_t spdt

    int bladerf_schedule_retune(bladerf *dev, int ch, uint64_t timestamp, uint64_t frequency, bladerf_quick_tune *quick_tune)

    int bladerf_cancel_scheduled_retunes(bladerf *dev, int ch)

    int bladerf_get_quick_tune(bladerf *dev, int ch, bladerf_quick_tune *quick_tune)

    int bladerf_free_quick_tune(bladerf *dev, int ch, const bladerf_quick_tune *quick_tune)

    int bladerf_reset_quick_tunes(bladerf *dev, int ch)

    enum: BLADERF_QUICK_TUNE_PROFILE_LEN
    enum: BLADERF_QUICK_TUNE_NIOS_SLOTS

    int bladerf_get_quick_tune_profile(bladerf *dev, int ch, const bladerf_quick_tune *quick_tune, uint8_t *profile)

    int bladerf_load_quick_tune_profile(bladerf *dev, int ch, const uint8_t *profile, uint16_t nios_slot, bladerf_quick_tune *quick_tune)

    ctypedef enum bladerf_rx_sweep_status:
        BLADERF_RX_SWEEP_SUCCESS
        BLADERF_RX_SWEEP_FAILED
        BLADERF_RX_SWEEP_LOST
        BLADERF_RX_SWEEP_CANCELLED
        BLADERF_RX_SWEEP_END

    enum: BLADERF_RX_SWEEP_F_EXECUTED_VALID
    enum: BLADERF_RX_SWEEP_F_PLL_LOCKED
    enum: BLADERF_RX_SWEEP_F_READBACK_MISMATCH
    enum: BLADERF_RX_SWEEP_F_CERTIFIED
    enum: BLADERF_RX_SWEEP_F_READBACK_VALID
    enum: BLADERF_RX_SWEEP_QUEUE_DEPTH

    cdef struct bladerf_rx_sweep_record:
        uint32_t sequence
        uint8_t status
        uint8_t flags
        uint8_t failure_stage
        uint16_t nios_profile
        uint64_t frequency
        uint64_t readback_frequency
        uint64_t scheduled_timestamp
        uint64_t executed_timestamp
        uint64_t certified_start

    int bladerf_rx_sweep_begin(bladerf *dev, int ch, uint64_t settle_samples)

    int bladerf_rx_sweep_schedule(bladerf *dev, int ch, uint64_t timestamp, uint64_t frequency, const bladerf_quick_tune *quick_tune, uint32_t *sequence)

    int bladerf_rx_sweep_completions(bladerf *dev, int ch, bladerf_rx_sweep_record *records, unsigned int max_records, unsigned int *count)

    int bladerf_rx_sweep_end(bladerf *dev, int ch)

    c_bool bladerf_rx_sweep_label(const bladerf_rx_sweep_record *records, unsigned int count, uint64_t timestamp, unsigned int *index)

    const uint64_t BLADERF_RX_GAIN_TABLE_REGION_0_END_HZ
    const uint64_t BLADERF_RX_GAIN_TABLE_REGION_1_END_HZ

    unsigned int bladerf_rx_gain_table_region(uint64_t frequency)

    ctypedef enum bladerf_correction:
        BLADERF_CORR_DCOFF_I
        BLADERF_CORR_DCOFF_Q
        BLADERF_CORR_PHASE
        BLADERF_CORR_GAIN

    int bladerf_set_correction(bladerf *dev, int ch, bladerf_correction corr, int16_t value)

    int bladerf_get_correction(bladerf *dev, int ch, bladerf_correction corr, int16_t *value)

    ctypedef enum bladerf_format:
        BLADERF_FORMAT_SC16_Q11
        BLADERF_FORMAT_SC16_Q11_PACKED
        BLADERF_FORMAT_SC16_Q11_META
        BLADERF_FORMAT_PACKET_META
        BLADERF_FORMAT_SC8_Q7
        BLADERF_FORMAT_SC8_Q7_META

    cdef struct bladerf_metadata:
        uint64_t timestamp
        uint32_t flags
        uint32_t status
        unsigned int actual_count
        uint8_t rx_epoch_id
        uint8_t rx_epoch_id_valid
        uint8_t rx_clipping_flags
        uint8_t reserved[29]

    int bladerf_interleave_stream_buffer(bladerf_channel_layout layout, bladerf_format format, unsigned int buffer_size, void *samples)

    int bladerf_deinterleave_stream_buffer(bladerf_channel_layout layout, bladerf_format format, unsigned int buffer_size, void *samples)

    int bladerf_enable_module(bladerf *dev, int ch, c_bool enable)

    int bladerf_get_timestamp(bladerf *dev, bladerf_direction dir, uint64_t *timestamp)
    int bladerf_get_loss_event_count(bladerf *dev, bladerf_direction dir, uint64_t *count)

    int bladerf_sync_config(bladerf *dev, bladerf_channel_layout layout, bladerf_format format, unsigned int num_buffers, unsigned int buffer_size, unsigned int num_transfers, unsigned int stream_timeout)

    int bladerf_sync_tx(bladerf *dev, const void *samples, unsigned int num_samples, bladerf_metadata *metadata, unsigned int timeout_ms)

    int bladerf_sync_rx(bladerf *dev, void *samples, unsigned int num_samples, bladerf_metadata *metadata, unsigned int timeout_ms)

    void *BLADERF_STREAM_NO_DATA
    void *BLADERF_STREAM_REUSE_BUFFER

    ctypedef void *(*bladerf_stream_cb)(bladerf *dev, bladerf_stream *stream, bladerf_metadata *meta, void *samples, size_t num_samples, void *user_data)

    int bladerf_init_stream(bladerf_stream **stream, bladerf *dev, bladerf_stream_cb callback, void ***buffers, size_t num_buffers, bladerf_format format, size_t samples_per_buffer, size_t num_transfers, void *user_data)

    int bladerf_start_stream 'bladerf_stream' (bladerf_stream *stream, bladerf_channel_layout layout)

    int bladerf_submit_stream_buffer(bladerf_stream *stream, void *buffer, unsigned int timeout_ms)

    int bladerf_submit_stream_buffer_nb(bladerf_stream *stream, void *buffer)

    void bladerf_deinit_stream(bladerf_stream *stream)

    int bladerf_set_stream_timeout(bladerf *dev, bladerf_direction dir, unsigned int timeout)

    int bladerf_get_stream_timeout(bladerf *dev, bladerf_direction dir, unsigned int *timeout)

    int bladerf_flash_firmware(bladerf *dev, const char *firmware)

    int bladerf_load_fpga(bladerf *dev, const char *fpga)

    int bladerf_flash_fpga(bladerf *dev, const char *fpga_image)

    int bladerf_erase_stored_fpga(bladerf *dev)

    int bladerf_device_reset(bladerf *dev)

    int bladerf_get_fw_log(bladerf *dev, const char *filename)

    int bladerf_jump_to_bootloader(bladerf *dev)

    int bladerf_get_bootloader_list(bladerf_devinfo **list)

    int bladerf_load_fw_from_bootloader(const char *device_identifier, bladerf_backend backend, uint8_t bus, uint8_t addr, const char *file)

    ctypedef enum bladerf_image_type:
        BLADERF_IMAGE_TYPE_INVALID
        BLADERF_IMAGE_TYPE_RAW
        BLADERF_IMAGE_TYPE_FIRMWARE
        BLADERF_IMAGE_TYPE_FPGA_40KLE
        BLADERF_IMAGE_TYPE_FPGA_115KLE
        BLADERF_IMAGE_TYPE_FPGA_A4
        BLADERF_IMAGE_TYPE_FPGA_A9
        BLADERF_IMAGE_TYPE_CALIBRATION
        BLADERF_IMAGE_TYPE_RX_DC_CAL
        BLADERF_IMAGE_TYPE_TX_DC_CAL
        BLADERF_IMAGE_TYPE_RX_IQ_CAL
        BLADERF_IMAGE_TYPE_TX_IQ_CAL
        BLADERF_IMAGE_TYPE_FPGA_A5
        BLADERF_IMAGE_TYPE_GAIN_CAL

    const int BLADERF_IMAGE_MAGIC_LEN

    const int BLADERF_IMAGE_CHECKSUM_LEN

    const int BLADERF_IMAGE_RESERVED_LEN

    cdef struct bladerf_image:
        char magic[BLADERF_IMAGE_MAGIC_LEN + 1]
        uint8_t checksum[BLADERF_IMAGE_CHECKSUM_LEN]
        bladerf_version version
        uint64_t timestamp
        char serial[BLADERF_SERIAL_LENGTH + 1]
        char reserved[BLADERF_IMAGE_RESERVED_LEN]
        bladerf_image_type type
        uint32_t address
        uint32_t length
        uint8_t *data

    bladerf_image *bladerf_alloc_image(bladerf *dev, bladerf_image_type type, uint32_t address, uint32_t length)

    bladerf_image *bladerf_alloc_cal_image(bladerf *dev, bladerf_fpga_size fpga_size, uint16_t vctcxo_trim)

    void bladerf_free_image(bladerf_image *image)

    int bladerf_image_write(bladerf *dev, bladerf_image *image, const char *file)

    int bladerf_image_read(bladerf_image *image, const char *file)

    ctypedef enum bladerf_vctcxo_tamer_mode:
        BLADERF_VCTCXO_TAMER_INVALID
        BLADERF_VCTCXO_TAMER_DISABLED
        BLADERF_VCTCXO_TAMER_1_PPS
        BLADERF_VCTCXO_TAMER_10_MHZ

    int bladerf_set_vctcxo_tamer_mode(bladerf *dev, bladerf_vctcxo_tamer_mode mode)

    int bladerf_get_vctcxo_tamer_mode(bladerf *dev, bladerf_vctcxo_tamer_mode *mode)

    int bladerf_get_vctcxo_trim(bladerf *dev, uint16_t *trim)

    int bladerf_trim_dac_write(bladerf *dev, uint16_t val)

    int bladerf_trim_dac_read(bladerf *dev, uint16_t *val)

    ctypedef enum bladerf_tuning_mode:
        BLADERF_TUNING_MODE_INVALID
        BLADERF_TUNING_MODE_HOST
        BLADERF_TUNING_MODE_FPGA

    int bladerf_set_tuning_mode(bladerf *dev, bladerf_tuning_mode mode)

    int bladerf_get_tuning_mode(bladerf *dev, bladerf_tuning_mode *mode)

    int bladerf_read_trigger(bladerf *dev, int ch, bladerf_trigger_signal signal, uint8_t *val)

    int bladerf_write_trigger(bladerf *dev, int ch, bladerf_trigger_signal signal, uint8_t val)

    int bladerf_wishbone_master_read(bladerf *dev, uint32_t addr, uint32_t *data)

    int bladerf_wishbone_master_write(bladerf *dev, uint32_t addr, uint32_t val)

    int bladerf_config_gpio_read(bladerf *dev, uint32_t *val)

    int bladerf_config_gpio_write(bladerf *dev, uint32_t val)

    int bladerf_config_gpio_write_raw(bladerf *dev, uint32_t val)

    int bladerf_erase_flash(bladerf *dev, uint32_t erase_block, uint32_t count)

    int bladerf_erase_flash_bytes(bladerf *dev, uint32_t address, uint32_t length)

    int bladerf_read_flash(bladerf *dev, uint8_t *buf, uint32_t page, uint32_t count)

    int bladerf_read_flash_bytes(bladerf *dev, uint8_t *buf, uint32_t address, uint32_t bytes)

    int bladerf_write_flash(bladerf *dev, const uint8_t *buf, uint32_t page, uint32_t count)

    int bladerf_write_flash_bytes(bladerf *dev, const uint8_t *buf, uint32_t address, uint32_t length)

    int bladerf_lock_otp(bladerf *dev)

    int bladerf_read_otp(bladerf *dev, uint8_t *buf)

    int bladerf_write_otp(bladerf *dev, uint8_t *buf)

    int bladerf_set_rf_port(bladerf *dev, int ch, const char *port)

    int bladerf_get_rf_port(bladerf *dev, int ch, const char **port)

    int bladerf_get_rf_ports(bladerf *dev, int ch, const char **ports, unsigned int count)

    ctypedef enum bladerf_feature:
        BLADERF_FEATURE_DEFAULT
        BLADERF_FEATURE_OVERSAMPLE

    int bladerf_enable_feature(bladerf *dev, bladerf_feature feature, c_bool enable)

    int bladerf_get_feature(bladerf *dev, bladerf_feature *feature)

    cdef struct bladerf_gain_cal_entry:
        uint64_t freq
        double gain_corr
    
    cdef struct bladerf_gain_cal_tbl:
        bladerf_version version
        int ch
        c_bool enabled
        uint32_t n_entries
        uint64_t start_freq
        uint64_t stop_freq
        bladerf_gain_cal_entry *entries
        int gain_target
        size_t file_path_len
        char *file_path
        int state  # enum gain_cal_state, nested in the C struct (invisible to C++)

    int bladerf_load_gain_calibration(bladerf *dev, int ch, const char *cal_file_loc)

    int bladerf_enable_gain_calibration(bladerf *dev, int ch, c_bool en)

    int bladerf_get_gain_calibration(bladerf *dev, int ch, const bladerf_gain_cal_tbl **tbl)

    int bladerf_get_gain_calibration_copy(bladerf *dev, int ch, bladerf_gain_cal_tbl *copy)

    void bladerf_free_gain_calibration_copy(bladerf_gain_cal_tbl *copy)

    int bladerf_get_gain_target(bladerf *dev, int ch, int *gain_target)

    ctypedef enum bladerf_log_level:
        BLADERF_LOG_LEVEL_VERBOSE
        BLADERF_LOG_LEVEL_DEBUG
        BLADERF_LOG_LEVEL_INFO
        BLADERF_LOG_LEVEL_WARNING
        BLADERF_LOG_LEVEL_ERROR
        BLADERF_LOG_LEVEL_CRITICAL
        BLADERF_LOG_LEVEL_SILENT

    void bladerf_log_set_verbosity(bladerf_log_level level)

    void bladerf_library_version 'bladerf_version' (bladerf_version *version)

    const char *bladerf_strerror(int error)

    # ADR-0207 BLADE_RF_EVENT_DRIVEN_RF_STATE_001
    ctypedef enum bladerf_rf_state:
        BLADERF_RF_STATE_IDLE
        BLADERF_RF_STATE_CONFIG_PENDING
        BLADERF_RF_STATE_SPI_PROGRAMMING
        BLADERF_RF_STATE_PLL_ACQUIRING
        BLADERF_RF_STATE_PLL_LOCKED
        BLADERF_RF_STATE_CALIBRATING
        BLADERF_RF_STATE_RX_PATH_ARMING
        BLADERF_RF_STATE_RX_DATA_INVALID
        BLADERF_RF_STATE_RX_DATA_VALID
        BLADERF_RF_STATE_ERROR

    ctypedef enum bladerf_rf_event_type:
        BLADERF_RF_EVT_CONFIG_ACCEPTED
        BLADERF_RF_EVT_SPI_DONE
        BLADERF_RF_EVT_RX_PLL_LOCKED
        BLADERF_RF_EVT_ENSM_RX
        BLADERF_RF_EVT_RX_BBDC_CAL_DONE
        BLADERF_RF_EVT_RX_RFDC_CAL_DONE
        BLADERF_RF_EVT_RX_QUAD_CAL_DONE
        BLADERF_RF_EVT_RX_DATAPATH_ARMED
        BLADERF_RF_EVT_RX_EPOCH_INVALID
        BLADERF_RF_EVT_RX_EPOCH_VALID
        BLADERF_RF_EVT_ERROR
        BLADERF_RF_EVT_LO_SET_RETURNED
        BLADERF_RF_EVT_LO_READBACK_MATCH
        BLADERF_RF_EVT_RX_FIRST_VALID_HOST_DATA
        BLADERF_RF_EVT_SPI_WRITE_BEGIN
        BLADERF_RF_EVT_CONTROL_PLANE_CONFIRMED
        BLADERF_RF_EVT_NIOS_RETUNE_BEGIN
        BLADERF_RF_EVT_NIOS_RETUNE_USB_OUT_DONE
        BLADERF_RF_EVT_NIOS_RETUNE_RESPONSE
        BLADERF_RF_EVT_RX_DATA_INVALIDATED
        BLADERF_RF_EVT_RX_STREAM_OVERRUN
        BLADERF_RF_EVT_RX_FORMAT_UNSUPPORTED
        BLADERF_RF_EVT_RX_DATA_WITHHELD
        BLADERF_RF_EVT_RX_EPOCH_ABORT_FAILED
        BLADERF_RF_EVT_RX_DATA_RESUMED
        BLADERF_RF_EVT_RX_BBPLL_LOCKED
        BLADERF_RF_EVT_RX_LAYOUT_UNSUPPORTED
        BLADERF_RF_EVT_RX_INVALIDATION_CHANNEL
        BLADERF_RF_EVT_RX_CAPTURE_CLOSED
        BLADERF_RF_EVT_RX_ADC_CLIPPING
        BLADERF_RF_EVT_TX_LINK_VALID
        BLADERF_RF_EVT_TX_UNDERRUN
        BLADERF_RF_EVT_TX_LINK_FAULT
        BLADERF_RF_EVT_TX_STATUS_UNAVAILABLE
        BLADERF_RF_EVT_TX_STREAM_STOPPED
        BLADERF_RF_EVT_TX_COUNTER_RESET
        BLADERF_RF_EVT_TX_STATUS_RECOVERED
        BLADERF_RF_EVT_TX_EPOCH_INVALID
        BLADERF_RF_EVT_TX_TRANSPORT_ERROR
        BLADERF_RF_EVT_TX_RFIC_STATE_VALID
        BLADERF_RF_EVT_TX_RFIC_STATE_INVALID
        BLADERF_RF_EVT_TX_RETUNE_FAILED
        BLADERF_RF_EVT_TX_RETUNE_PENDING
        BLADERF_RF_EVT_TX_RETUNE_APPLIED
        BLADERF_RF_EVT_TX_RETUNE_COMPLETION_LOST
        BLADERF_RF_EVT_TX_RETUNE_VALID
        BLADERF_RF_EVT_TX_FREQUENCY_INVALID
        BLADERF_RF_EVT_TX_CONFIGURATION_INVALID
        BLADERF_RF_EVT_RX_RETUNE_FAILED
        BLADERF_RF_EVT_RX_RETUNE_STATUS_UNAVAILABLE
        BLADERF_RF_EVT_RX_SWEEP_BEGIN
        BLADERF_RF_EVT_RX_SWEEP_END

    ctypedef enum bladerf_rf_nios_failure_stage:
        BLADERF_RF_NIOS_FAILURE_NONE
        BLADERF_RF_NIOS_FAILURE_INVALID_REQUEST
        BLADERF_RF_NIOS_FAILURE_TIMER_READ
        BLADERF_RF_NIOS_FAILURE_QUEUE_FULL
        BLADERF_RF_NIOS_FAILURE_INVALID_TIMESTAMP
        BLADERF_RF_NIOS_FAILURE_PROFILE_SLOT_BUSY
        BLADERF_RF_NIOS_FAILURE_PROFILE_LOAD
        BLADERF_RF_NIOS_FAILURE_PEER_FREQUENCY_UNKNOWN
        BLADERF_RF_NIOS_FAILURE_FASTLOCK_SETUP_WRITE
        BLADERF_RF_NIOS_FAILURE_PLL_STATUS_READ
        BLADERF_RF_NIOS_FAILURE_PLL_LOCK_TIMEOUT
        BLADERF_RF_NIOS_FAILURE_RF_PORT_SELECT
        BLADERF_RF_NIOS_FAILURE_SPDT_SELECT
        BLADERF_RF_NIOS_FAILURE_LO_READBACK
        BLADERF_RF_NIOS_FAILURE_TX_QUAD_CALIBRATION
        BLADERF_RF_NIOS_FAILURE_RFIC_FAULTED
        BLADERF_RF_NIOS_FAILURE_SCHEDULE
        BLADERF_RF_NIOS_FAILURE_TIMER_STOPPED
        BLADERF_RF_NIOS_FAILURE_INTERNAL

    const uint32_t BLADERF_RF_REQUIRE_PLL_LOCKED
    const uint32_t BLADERF_RF_REQUIRE_ENSM_RX
    const uint32_t BLADERF_RF_REQUIRE_DATAPATH_ARMED
    const uint32_t BLADERF_RF_REQUIRE_EPOCH_VALID
    const uint32_t BLADERF_RF_REQUIRE_BBPLL_LOCKED
    const uint32_t BLADERF_RF_REQUIRE_FIRST_HOST_DATA
    const uint32_t BLADERF_RF_REQUIRE_RX_X2_HOST_DATA
    const uint32_t BLADERF_RF_REQUIRE_RX_RFDC_CAL_DONE
    const uint32_t BLADERF_RF_INVALIDATE_FREQUENCY
    const uint32_t BLADERF_RF_INVALIDATE_SAMPLE_RATE
    const uint32_t BLADERF_RF_INVALIDATE_BANDWIDTH
    const uint32_t BLADERF_RF_INVALIDATE_GAIN
    const uint32_t BLADERF_RF_INVALIDATE_GAIN_MODE
    const uint32_t BLADERF_RF_INVALIDATE_RF_PORT
    const uint32_t BLADERF_RF_INVALIDATE_CORRECTION
    const uint32_t BLADERF_RF_INVALIDATE_RX_MUX
    const uint32_t BLADERF_RF_INVALIDATE_LOOPBACK
    const uint32_t BLADERF_RF_INVALIDATE_MODULE
    const uint32_t BLADERF_RF_INVALIDATE_RFIC_REG
    const uint32_t BLADERF_RF_INVALIDATE_RX_FIR
    const uint32_t BLADERF_RF_INVALIDATE_CLOCK
    const uint32_t BLADERF_RF_INVALIDATE_STREAM_CONFIG
    const uint32_t BLADERF_RF_INVALIDATE_TUNING_MODE
    const uint32_t BLADERF_RF_INVALIDATE_DEVICE_RESET
    const uint32_t BLADERF_RF_INVALIDATE_FPGA_RELOAD
    const uint32_t BLADERF_RF_INVALIDATE_BOOTLOADER
    const uint32_t BLADERF_RF_INVALIDATE_FPGA_RX_FAULT
    const uint32_t BLADERF_RF_FPGA_RX_FAULT_CAUSES_VALID
    const uint32_t BLADERF_RF_FPGA_RX_FAULT_SPEED_MISMATCH
    const uint32_t BLADERF_RF_FPGA_RX_FAULT_START_NO_PROGRESS
    const uint32_t BLADERF_RF_FPGA_RX_FAULT_GPIF_TIMEOUT
    const uint32_t BLADERF_RF_FPGA_RX_FAULT_PROTOCOL_ERROR
    const uint32_t BLADERF_RF_FPGA_RX_FAULT_FIFO_ABORT
    const uint32_t BLADERF_RF_INVALIDATE_FPGA_STATUS_UNAVAILABLE
    const uint32_t BLADERF_RF_INVALIDATE_RFIC_PLL_UNLOCKED
    const uint32_t BLADERF_RF_INVALIDATE_RFIC_ENSM_NOT_RX
    const uint32_t BLADERF_RF_INVALIDATE_RFIC_STATUS_UNAVAILABLE
    const uint32_t BLADERF_RF_INVALIDATE_RFIC_BBPLL_UNLOCKED
    const uint32_t BLADERF_RF_INVALIDATE_FPGA_RX_LOSS_STATUS_UNAVAILABLE
    const uint32_t BLADERF_RF_INVALIDATE_TX_FIR
    const uint32_t BLADERF_RF_INVALIDATE_CONFIG_GPIO
    const uint32_t BLADERF_RF_INVALIDATE_WISHBONE
    const uint32_t BLADERF_RF_INVALIDATE_FEATURE
    const uint32_t BLADERF_RF_INVALIDATE_RX_CHANNEL_STATE_CHANGED
    const uint32_t BLADERF_RF_INVALIDATE_RX_CHANNEL_STATUS_UNAVAILABLE
    const uint32_t BLADERF_RF_INVALIDATE_TRIGGER
    const uint32_t BLADERF_RF_STREAM_STATUS_OVERRUN
    const uint32_t BLADERF_RF_STREAM_STATUS_FPGA_RX_LOSS
    const uint32_t BLADERF_RF_STREAM_STATUS_SYNC_RX_QUEUE
    const uint32_t BLADERF_RF_STREAM_STATUS_ASYNC_USB
    const uint32_t BLADERF_RF_STREAM_STATUS_TIMESTAMP_DISCONTINUITY
    const uint32_t BLADERF_RF_STREAM_STATUS_RUNTIME_STATE_FAULT
    const uint32_t BLADERF_RF_STREAM_STATUS_SYNC_RX_RING_FULL
    const uint32_t BLADERF_RF_STREAM_STATUS_SYNC_RX_REORDER
    const uint32_t BLADERF_RF_STREAM_STATUS_SYNC_RX_SEQUENCE_TRACKER
    const uint32_t BLADERF_RF_EVENT_F_FPGA_TIMESTAMP_VALID
    const uint32_t BLADERF_RF_EVENT_F_NIOS_FAILURE_STAGE_VALID
    const uint32_t BLADERF_RF_EVENT_F_RX_CLIPPING_RX1
    const uint32_t BLADERF_RF_EVENT_F_RX_CLIPPING_RX2
    const uint32_t BLADERF_RF_EVENT_F_RX_X2_LAYOUT
    const uint32_t BLADERF_RF_EVENT_F_TRANSITION_RX2
    const uint32_t BLADERF_RF_EVENT_F_TRANSITION_CHANNEL_VALID
    const uint32_t BLADERF_RF_EVENT_F_SOURCE_PROVENANCE_UNKNOWN
    const uint32_t BLADERF_RF_WITHHELD_EPOCH_UNCERTIFIED
    const uint32_t BLADERF_RF_WITHHELD_EPOCH_OR_TIMESTAMP_MISMATCH
    const uint32_t BLADERF_RF_WITHHELD_TIMESTAMP_DISCONTINUITY
    const uint32_t BLADERF_RF_WITHHELD_SHORT_TRANSFER
    const uint32_t BLADERF_RF_WITHHELD_USB_OVERFLOW
    const uint32_t BLADERF_RF_WITHHELD_USB_TRANSFER_ERROR
    const uint32_t BLADERF_RF_WITHHELD_USB_TIMEOUT
    const uint32_t BLADERF_RF_WITHHELD_DEVICE_LOST
    const uint32_t BLADERF_RF_WITHHELD_SYNC_TIMEOUT
    const uint32_t BLADERF_RF_WITHHELD_RX_CHANNEL_SELECTION

    cdef struct bladerf_rf_event:
        uint64_t host_monotonic_ns
        uint64_t fpga_timestamp
        uint32_t transaction_id
        uint32_t epoch_id
        uint64_t requested_rx_lo_hz
        uint64_t readback_rx_lo_hz
        uint32_t rfic_status
        bladerf_rf_state fpga_state
        bladerf_rf_event_type event_type
        uint32_t flags
        int32_t error_code

    cdef struct bladerf_rx_transition_nios_timing:
        c_bool transaction_retained
        c_bool nios_retune_observed
        c_bool device_duration_valid
        uint8_t timing_valid_mask
        uint64_t device_duration_ticks
        uint32_t profile_load_ticks
        uint32_t gain_table_ticks
        uint32_t pll_ticks
        uint32_t other_ticks
        uint32_t gain_loader_active_ticks
        uint32_t gain_loader_gap_ticks
        uint32_t gain_loader_spi_command_us
        uint32_t gain_loader_arbiter_us

    cdef struct bladerf_rx_transition_request:
        uint64_t target_frequency_hz
        uint32_t required_events_mask
        uint32_t timeout_ms
        c_bool require_rx_data_valid
        uint32_t epoch_settle_samples

    int bladerf_rx_transition_begin(bladerf *dev, int ch,
        const bladerf_rx_transition_request *request, uint32_t *transaction_id)

    int bladerf_rx_transition_begin_quick_tune(bladerf *dev, int ch,
        const bladerf_rx_transition_request *request,
        const bladerf_quick_tune *quick_tune, uint32_t *transaction_id)

    int bladerf_rx_transition_wait(bladerf *dev, uint32_t transaction_id,
        bladerf_rf_event *final_event, uint32_t timeout_ms)

    int bladerf_rx_capture_close(bladerf *dev, int ch)

    int bladerf_rx_transition_get_events(bladerf *dev,
        uint32_t transaction_id, bladerf_rf_event *events, uint32_t capacity,
        uint32_t *event_count, c_bool *history_complete)

    int bladerf_rf_events_get_since(bladerf *dev, uint64_t after_sequence,
        bladerf_rf_event *events, uint32_t capacity, uint32_t *event_count,
        uint64_t *next_sequence, c_bool *history_complete)

    int bladerf_rx_transition_get_nios_timing(bladerf *dev,
        uint32_t transaction_id, bladerf_rx_transition_nios_timing *timing)

cdef extern from 'bladeRF2.h' nogil:
    ctypedef enum bladerf_bist_tone_mode:
        BLADERF_BIST_TONE_DISABLE
        BLADERF_BIST_TONE_TX
        BLADERF_BIST_TONE_RX

    int bladerf_set_bist_tone(bladerf *dev, bladerf_bist_tone_mode mode,
        uint32_t frequency_hz, uint32_t level_db, uint8_t channel_mask)

    int bladerf_set_rx_qec_tracking(bladerf *dev, int channel, c_bool enable)

    int bladerf_get_rx_qec_tracking(bladerf *dev, int channel,
        c_bool *enable)

    int bladerf_set_rx_tracking_config(bladerf *dev, c_bool bbdc_enable,
        c_bool rfdc_enable, uint8_t qec_mask)

    int bladerf_get_rx_tracking_config(bladerf *dev, c_bool *bbdc_enable,
        c_bool *rfdc_enable, uint8_t *qec_mask)

    int bladerf_get_rx_bbdc_tracking_words(bladerf *dev, int channel,
        uint16_t *i_word, uint16_t *q_word)

    int bladerf_set_rx_corrections_bypass(bladerf *dev, c_bool bypass)

    cdef struct bladerf_rx_spatial_fir_status:
        uint32_t host_generation
        uint8_t fpga_tag
        c_bool bypass_active
        c_bool identity
        c_bool both_lanes
        c_bool sat_rx1
        c_bool sat_rx2
        uint8_t rx_epoch_id
        uint32_t rx_transaction_id

    int bladerf_set_rx_spatial_fir(bladerf *dev, const int16_t coef[2][2][5][2])

    int bladerf_get_rx_spatial_fir(bladerf *dev, int16_t coef[2][2][5][2],
        bladerf_rx_spatial_fir_status *st)

    int bladerf_reset_rx_spatial_fir(bladerf *dev)

    int bladerf_get_rx_spatial_fir_status(bladerf *dev,
        bladerf_rx_spatial_fir_status *st)

    int bladerf_get_bias_tee(bladerf *dev, int ch, c_bool *enable)

    int bladerf_set_bias_tee(bladerf *dev, int ch, c_bool enable)

    int bladerf_get_rfic_register(bladerf *dev, uint16_t address, uint8_t *val)

    int bladerf_set_rfic_register(bladerf *dev, uint16_t address, uint8_t val)
    int bladerf_get_rffe_control(bladerf *dev, uint32_t *value)
    int bladerf_get_rx_fpga_iqcor_mask(bladerf *dev, uint8_t *mask)
    int bladerf_get_rx_fpga_adc_chan_regs(bladerf *dev, uint8_t ch, uint32_t *regs)
    int bladerf_set_rx_fpga_iqcor_mask(bladerf *dev, uint8_t mask)
    int bladerf_get_rx_fpga_dcfilt_mask(bladerf *dev, uint8_t *mask)
    int bladerf_set_rx_fpga_dcfilt_mask(bladerf *dev, uint8_t mask)
    int bladerf_get_rx_fpga_adc_channel_control(bladerf *dev, uint32_t values[4])
    int bladerf_set_rx_fpga_adc_enable_mask(bladerf *dev, uint8_t mask)

    int bladerf_get_rfic_temperature(bladerf *dev, float *val)

    int bladerf_get_rfic_rssi(bladerf *dev, int ch, int32_t *pre_rssi, int32_t *sym_rssi)

    int bladerf_get_rfic_ctrl_out(bladerf *dev, uint8_t *ctrl_out)

    ctypedef enum bladerf_rfic_rxfir:
        BLADERF_RFIC_RXFIR_BYPASS
        BLADERF_RFIC_RXFIR_CUSTOM
        BLADERF_RFIC_RXFIR_DEC1
        BLADERF_RFIC_RXFIR_DEC2
        BLADERF_RFIC_RXFIR_DEC4

    ctypedef enum bladerf_rfic_txfir:
        BLADERF_RFIC_TXFIR_BYPASS
        BLADERF_RFIC_TXFIR_CUSTOM
        BLADERF_RFIC_TXFIR_INT1
        BLADERF_RFIC_TXFIR_INT2
        BLADERF_RFIC_TXFIR_INT4

    int bladerf_get_rfic_rx_fir(bladerf *dev, bladerf_rfic_rxfir *rxfir)

    int bladerf_set_rfic_rx_fir(bladerf *dev, bladerf_rfic_rxfir rxfir)

    int bladerf_get_rfic_tx_fir(bladerf *dev, bladerf_rfic_txfir *txfir)

    int bladerf_set_rfic_tx_fir(bladerf *dev, bladerf_rfic_txfir txfir)

    int bladerf_get_pll_lock_state(bladerf *dev, c_bool *locked)

    int bladerf_get_pll_enable(bladerf *dev, c_bool *enabled)

    int bladerf_set_pll_enable(bladerf *dev, c_bool enable)

    int bladerf_get_pll_refclk_range(bladerf *dev, const bladerf_range **range)

    int bladerf_get_pll_refclk(bladerf *dev, uint64_t *frequency)

    int bladerf_set_pll_refclk(bladerf *dev, uint64_t frequency)

    int bladerf_get_pll_register(bladerf *dev, uint8_t address, uint32_t *val)

    int bladerf_set_pll_register(bladerf *dev, uint8_t address, uint32_t val)

    ctypedef enum bladerf_power_sources:
        BLADERF_UNKNOWN
        BLADERF_PS_DC
        BLADERF_PS_USB_VBUS

    int bladerf_get_power_source(bladerf *dev, bladerf_power_sources *val)

    ctypedef enum bladerf_clock_select:
        CLOCK_SELECT_ONBOARD
        CLOCK_SELECT_EXTERNAL

    int bladerf_get_clock_select(bladerf *dev, bladerf_clock_select *sel)

    int bladerf_set_clock_select(bladerf *dev, bladerf_clock_select sel)

    int bladerf_get_clock_output(bladerf *dev, c_bool *state)

    int bladerf_set_clock_output(bladerf *dev, int enable)

    ctypedef enum bladerf_pmic_register:
        BLADERF_PMIC_CONFIGURATION
        BLADERF_PMIC_VOLTAGE_SHUNT
        BLADERF_PMIC_VOLTAGE_BUS
        BLADERF_PMIC_POWER
        BLADERF_PMIC_CURRENT
        BLADERF_PMIC_CALIBRATION

    int bladerf_get_pmic_register(bladerf *dev, bladerf_pmic_register reg, void *val)

    ctypedef struct bladerf_rf_switch_config:
        uint32_t tx1_rfic_port
        uint32_t tx1_spdt_port
        uint32_t tx2_rfic_port
        uint32_t tx2_spdt_port
        uint32_t rx1_rfic_port
        uint32_t rx1_spdt_port
        uint32_t rx2_rfic_port
        uint32_t rx2_spdt_port

    int bladerf_get_rf_switch_config(bladerf *dev, bladerf_rf_switch_config *config)

    struct bladerf_nios_ram_usage:
        uint32_t untouched
        uint32_t heap
        uint32_t stack
        uint32_t region

    int bladerf_get_nios_ram_usage(bladerf *dev, bladerf_nios_ram_usage *usage)

    struct bladerf_nios_i2c_diag:
        uint32_t regs
        uint32_t core
        uint32_t failure
        uint32_t failures
        uint32_t recovery

    int bladerf_get_nios_i2c_diag(bladerf *dev, bladerf_nios_i2c_diag *diag)

    int bladerf_get_fpga_image_path(bladerf *dev, char *path, size_t len)
