#ifndef SC6012U_USB_H
#define SC6012U_USB_H

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// Plustek SmartOffice SC6012U (Module 291U / 29AU) USB identifiers
#define SC6012U_VID      0x07B3
#define SC6012U_PID_291U 0x0E10
#define SC6012U_PID_292U 0x0E11
#define SC6012U_PID_29AU 0x0E32
#define SC6012U_PID      SC6012U_PID_291U

// Protocol constants (reverse-engineered from ScanAPI_x64.dll)
#define SC6012U_CBW_SIZE         22   // 0x16 bytes
#define SC6012U_CSW_SIZE         10   // 0x0A bytes
#define SC6012U_SENSE_SIZE       14   // 0x0E bytes
#define SC6012U_WIN_HDR_SIZE     8
#define SC6012U_WIN_DESC_SIZE    50   // 0x32 bytes
#define SC6012U_MAX_BULK_CHUNK   (1024 * 1024) // 0x100000

// Image composition (SET WINDOW byte 25)
typedef enum {
    SC6012U_MODE_BW   = 0,  // 1-bit Lineart
    SC6012U_MODE_GRAY = 2,  // 8-bit Grayscale
    SC6012U_MODE_RGB  = 5   // 24-bit RGB Color
} sc6012u_color_mode_t;

// Color dropout (SET WINDOW byte 43 bits 5..7)
typedef enum {
    SC6012U_DROPOUT_NONE  = 0x00,
    SC6012U_DROPOUT_RED   = 0x20,
    SC6012U_DROPOUT_GREEN = 0x40,
    SC6012U_DROPOUT_BLUE  = 0x60
} sc6012u_dropout_t;

// Status codes
typedef enum {
    SC6012U_OK              = 0,
    SC6012U_ERR_NO_DEVICE   = -1,
    SC6012U_ERR_OPEN        = -2,
    SC6012U_ERR_IO          = -3,
    SC6012U_ERR_BUSY        = -4,
    SC6012U_ERR_CHECK_COND  = -5,
    SC6012U_ERR_NO_PAPER    = -6,
    SC6012U_ERR_PAPER_JAM   = -7,
    SC6012U_ERR_COVER_OPEN  = -8,
    SC6012U_ERR_END_OF_PAGE = 1,
    SC6012U_ERR_PARAM       = -9,
    SC6012U_ERR_IMAGE_INFO  = -10,
    SC6012U_ERR_INCOMPLETE  = -11,
    SC6012U_ERR_MEMORY      = -12
} sc6012u_status_t;

// Scan configuration
typedef struct {
    uint16_t dpi_x;          // 100, 150, 200, 300, 600
    uint16_t dpi_y;          // 100, 150, 200, 300, 600
    uint32_t x_300;          // Upper-left X in 1/300 inch units
    uint32_t y_300;          // Upper-left Y in 1/300 inch units
    uint32_t width_300;      // Width in 1/300 inch units
    uint32_t height_300;     // Height in 1/300 inch units
    sc6012u_color_mode_t mode;
    uint8_t  bits_per_pixel; // 1 for BW, 8 for Gray/RGB
    bool     duplex;         // true = front + back (2 windows)
    uint8_t  threshold;      // 0..255 for BW
    uint8_t  brightness;     // 0..255 (128 = neutral)
    uint8_t  contrast;       // 0..255 (128 = neutral)
    sc6012u_dropout_t dropout;
    bool     continuous;     // true = continuous multi-sheet ADF (SEND 0x2A/0xA1: 36 00 00 00)
} sc6012u_scan_params_t;

// Device inquiry & info
typedef struct {
    bool     connected;
    uint16_t vid;
    uint16_t pid;
    uint8_t  pipe_bulk_in;
    uint8_t  pipe_bulk_out;
    uint8_t  pipe_int_in;
    uint16_t max_packet_in;
    uint16_t max_packet_out;
    char     vendor[16];
    char     product[24];
    char     firmware[16];
} sc6012u_device_info_t;

// Hardware sensor / status
typedef struct {
    bool     paper_present;
    bool     scanner_busy;
    bool     cover_flag;
    uint16_t ready_pages;    // BE bytes 2..3: non-zero when a sheet is ready to read
    uint32_t error_word;
    uint16_t status_code;
    uint8_t  raw_sensor[8];
    uint8_t  last_sense[SC6012U_SENSE_SIZE];
} sc6012u_hw_status_t;

// Geometry of a single side. The stride on the wire includes sensor padding.
typedef struct {
    uint8_t  layout;         // 0 = linear, 1 = three interleaved sensor sections
    uint16_t columns;        // offset 4: samples including padding
    uint16_t lines;
    uint32_t bytes_per_line; // offset 8: wire bytes per line, NOT the page length
    uint16_t width;          // active pixels, offset 26 for layout 1
    uint16_t gap;            // offset 28: padding between color planes
    uint16_t dpi_x, dpi_y;
    size_t   total_bytes;
} sc6012u_image_info_t;

typedef struct {
    sc6012u_image_info_t info;
    size_t received_bytes;
    size_t row_bytes;        // tight RGB24, gray8 or MSB-first packed BW (1 = black)
    uint8_t *pixels;         // caller owns this buffer on success, release with free()
} sc6012u_page_t;

typedef void (*sc6012u_log_cb_t)(const char *message, void *ctx);

typedef struct sc6012u_handle sc6012u_handle_t;

// Lifecycle
sc6012u_handle_t *sc6012u_create(void);
void sc6012u_destroy(sc6012u_handle_t *h);
void sc6012u_set_log_callback(sc6012u_handle_t *h, sc6012u_log_cb_t cb, void *ctx);

// Connection
bool sc6012u_is_device_present(void);
int  sc6012u_open(sc6012u_handle_t *h);
void sc6012u_close(sc6012u_handle_t *h);
bool sc6012u_is_open(sc6012u_handle_t *h);
int  sc6012u_get_device_info(sc6012u_handle_t *h, sc6012u_device_info_t *out_info);

// Low-level USB-SCSI protocol
int  sc6012u_usb_vendor_reset(sc6012u_handle_t *h);
int  sc6012u_scsi_cmd(sc6012u_handle_t *h,
                      const uint8_t cdb[12],
                      bool dir_in,
                      uint8_t *data,
                      uint32_t *data_len);

// High-level Scanner Operations
int  sc6012u_inquiry(sc6012u_handle_t *h, sc6012u_device_info_t *info);
int  sc6012u_read_paper_sensor(sc6012u_handle_t *h, sc6012u_hw_status_t *status);
int  sc6012u_read_device_status(sc6012u_handle_t *h, uint16_t *out_status_code);
int  sc6012u_set_adf_mode(sc6012u_handle_t *h, bool single_sheet);
int  sc6012u_set_window(sc6012u_handle_t *h, const sc6012u_scan_params_t *params);
int  sc6012u_start_scan(sc6012u_handle_t *h, bool duplex);
int  sc6012u_wait_scan_ready(sc6012u_handle_t *h, uint32_t timeout_ms);
int  sc6012u_read_image_info(sc6012u_handle_t *h, uint8_t side, sc6012u_image_info_t *info);
int  sc6012u_read_page(sc6012u_handle_t *h, uint8_t side,
                       const sc6012u_scan_params_t *params, sc6012u_page_t *page);
int  sc6012u_read_image_chunk(sc6012u_handle_t *h,
                              uint8_t side, // 0 = front, 1 = back
                              uint8_t *buf,
                              uint32_t request_len,
                              uint32_t *actual_len);
int  sc6012u_release_page(sc6012u_handle_t *h);
int  sc6012u_eject_paper(sc6012u_handle_t *h);
int  sc6012u_object_position(sc6012u_handle_t *h, uint8_t action);

// Packet builders (exposed for unit tests / protocol verification)
void sc6012u_build_cbw(uint8_t out_cbw[SC6012U_CBW_SIZE],
                       const uint8_t cdb[12],
                       bool dir_in,
                       uint32_t tag);
void sc6012u_build_adf_mode_payload(bool single_sheet, uint8_t out_payload[4]);
void sc6012u_build_release_page_cdb(uint8_t out_cdb[12]);
size_t sc6012u_build_set_window_payload(const sc6012u_scan_params_t *params,
                                        uint8_t *out_buf,
                                        size_t buf_cap);

#ifdef __cplusplus
}
#endif

#endif // SC6012U_USB_H
