#include "sc6012u_usb.h"

#include <stdlib.h>
#include <string.h>

// The USB layer splits each SCSI request into <= 1 MiB bulk transfers.
enum { MAX_READ_BYTES = 4 * 1024 * 1024, MAX_READ_ROWS = 1024 };

static uint16_t be16(const uint8_t *p) {
    return (uint16_t)((p[0] << 8) | p[1]);
}

// ScanAPI_x64.dll 0x180016060: read the base header first. Layout 1 requires
// another READ of the entire 30-byte descriptor, including the same header.
int sc6012u_read_image_info(sc6012u_handle_t *h, uint8_t side, sc6012u_image_info_t *info) {
    if (!h || !info || side > 1) return SC6012U_ERR_PARAM;
    memset(info, 0, sizeof(*info));
    uint8_t raw[30] = {0};
    uint8_t cdb[12] = {0x28, 0, 0x80, 0, 0x8A, side, 0, 0, 12};
    uint32_t len = cdb[8];
    int rc = sc6012u_scsi_cmd(h, cdb, true, raw, &len);
    if (rc != SC6012U_OK) return rc;
    if (len != 12 || raw[0] != side || raw[3] > 1) return SC6012U_ERR_IMAGE_INFO;

    if (raw[3] == 1) {
        len = cdb[8] = sizeof(raw);
        rc = sc6012u_scsi_cmd(h, cdb, true, raw, &len);
        if (rc != SC6012U_OK) return rc;
        if (len != sizeof(raw) || raw[0] != side || raw[3] != 1)
            return SC6012U_ERR_IMAGE_INFO;
        info->dpi_x = be16(raw + 14);
        info->dpi_y = be16(raw + 16);
        info->gap = be16(raw + 28);
    }
    info->layout = raw[3];
    info->columns = be16(raw + 4);
    info->lines = be16(raw + 6);
    info->bytes_per_line = ((uint32_t)be16(raw + 8) << 16) | be16(raw + 10);
    info->width = info->layout ? be16(raw + 26) : info->columns;
    if (!info->width || !info->columns || !info->lines ||
        !info->bytes_per_line || info->bytes_per_line > MAX_READ_BYTES ||
        info->bytes_per_line > SIZE_MAX / info->lines)
        return SC6012U_ERR_IMAGE_INFO;
    info->total_bytes = (size_t)info->bytes_per_line * info->lines;
    // Bound a corrupt descriptor before allocating. A 600 dpi 210 x 1270 mm
    // long page needs about 450 MB in RGB.
    if (info->total_bytes > 1024u * 1024u * 1024u) return SC6012U_ERR_IMAGE_INFO;
    return SC6012U_OK;
}

// ScanAPI_x64.dll 0x180008920. Each channel has one sample from each of
// three sensor sections in succession. A gap separates the channel planes.
// e.g. width 2592 => 864 samples/section, gap 64 => planes at 0, 2784, 5568.
static void unpack_line(const uint8_t *src, uint8_t *dst, const sc6012u_image_info_t *i,
                        const sc6012u_scan_params_t *params) {
    bool color = params->mode == SC6012U_MODE_RGB;
    if (!i->layout && params->mode != SC6012U_MODE_BW) {
        memcpy(dst, src, (size_t)i->width * (color ? 3 : 1));
        return;
    }
    const size_t section = i->layout ? i->width / 3 : i->width;
    const size_t plane = i->width + 3u * i->gap;
    if (params->mode == SC6012U_MODE_BW) memset(dst, 0, (i->width + 7u) / 8);
    for (size_t tap = 0; tap < (i->layout ? 3u : 1u); tap++) {
        for (size_t j = 0; j < section; j++) {
            size_t x = tap * section + j;
            size_t k = i->layout ? j * 3 + tap : j;
            if (color) {
                dst[3*x]     = src[k];
                dst[3*x + 1] = src[plane + k];
                dst[3*x + 2] = src[2*plane + k];
            } else if (params->mode == SC6012U_MODE_GRAY) {
                dst[x] = src[k];
            } else if (src[k] < params->threshold) {
                dst[x / 8] |= (uint8_t)(0x80u >> (x % 8));
            }
        }
    }
}

int sc6012u_read_page(sc6012u_handle_t *h, uint8_t side,
                       const sc6012u_scan_params_t *params, sc6012u_page_t *page) {
    if (!page || !params) return SC6012U_ERR_PARAM;
    memset(page, 0, sizeof(*page));
    sc6012u_image_info_t *info = &page->info;
    int rc = sc6012u_read_image_info(h, side, info);
    if (rc != SC6012U_OK) return rc;

    uint32_t width = info->width;
    uint32_t stride = info->bytes_per_line;
    if (info->layout && width % 3 != 0) return SC6012U_ERR_IMAGE_INFO;
    switch (params->mode) {
        case SC6012U_MODE_RGB:
            page->row_bytes = 3u * width;
            if (stride < page->row_bytes + 6u * info->gap) return SC6012U_ERR_IMAGE_INFO;
            break;
        case SC6012U_MODE_GRAY:
        case SC6012U_MODE_BW:
            if (stride < width || stride >= width * 3u) return SC6012U_ERR_IMAGE_INFO;
            page->row_bytes = params->mode == SC6012U_MODE_BW ? (width + 7u) / 8 : width;
            break;
        default: return SC6012U_ERR_PARAM;
    }

    // ScanAPI_x64.dll 0x180003160: page length is stride * lines. Read only
    // whole rows, using a bounded staging buffer even for long originals.
    uint32_t block_rows = MAX_READ_BYTES / stride;
    if (block_rows > MAX_READ_ROWS) block_rows = MAX_READ_ROWS;
    if (block_rows > info->lines) block_rows = info->lines;
    uint8_t *block = malloc((size_t)block_rows * stride);
    uint8_t *pixels = malloc(page->row_bytes * info->lines);
    if (!block || !pixels) {
        free(block);
        free(pixels);
        return SC6012U_ERR_MEMORY;
    }
    uint32_t y = 0;
    while (y < info->lines) {
        uint32_t rows = info->lines - y;
        if (rows > block_rows) rows = block_rows;
        uint32_t request = rows * stride, got = 0;
        rc = sc6012u_read_image_chunk(h, side, block, request, &got);
        if (rc != SC6012U_OK && rc != SC6012U_ERR_END_OF_PAGE) break;
        page->received_bytes += got;
        // The scanner normally reports CHECK CONDITION / EOM with the last
        // full payload. Never publish an early EOM, zero read, or split row.
        if (!got || got > request || got % stride ||
            (rc == SC6012U_ERR_END_OF_PAGE && page->received_bytes != info->total_bytes)) {
            rc = SC6012U_ERR_INCOMPLETE;
            break;
        }
        rc = SC6012U_OK;
        for (uint32_t offset = 0; offset < got; offset += stride, y++)
            unpack_line(block + offset, pixels + y * page->row_bytes, info, params);
    }
    free(block);
    if (rc != SC6012U_OK) {
        free(pixels);
        return rc;
    }
    page->pixels = pixels;
    return SC6012U_OK;
}
