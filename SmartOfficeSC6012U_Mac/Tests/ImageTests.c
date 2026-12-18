// Link only sc6012u_image.c. These two transport stubs never open a device.
#include "sc6012u_usb.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct sc6012u_handle {
    uint8_t header[30];
    uint8_t side;
    const uint8_t *wire;
    size_t cursor;
    unsigned info_reads, payload_reads;
    bool short_header, short_extension, early_end, zero_read, misaligned, fail, short_block;
};

int sc6012u_scsi_cmd(sc6012u_handle_t *h, const uint8_t cdb[12], bool dir_in,
                     uint8_t *data, uint32_t *len) {
    assert(dir_in && cdb[0] == 0x28 && cdb[2] == 0x80 && cdb[4] == 0x8A);
    assert(cdb[5] == h->side && cdb[8] == *len);
    assert(*len == (h->info_reads++ ? 30u : 12u));
    if ((*len == 12 && h->short_header) || (*len == 30 && h->short_extension)) --*len;
    memcpy(data, h->header, *len);
    return 0;
}

int sc6012u_read_image_chunk(sc6012u_handle_t *h, uint8_t side, uint8_t *buf,
                              uint32_t req, uint32_t *got) {
    assert(side == h->side && req && req <= 4194304);
    ++h->payload_reads;
    *got = req;
    if (h->fail) return SC6012U_ERR_IO;
    if (h->zero_read) *got = 0;
    if (h->misaligned) *got -= 1;
    if (h->short_block && h->cursor == 0) *got /= 2;
    if (h->wire) {
        memcpy(buf, h->wire + h->cursor, *got);
    } else {
        // Real SC6012U metadata from the malformed PDF's first sheet.
        assert(req == (h->cursor < 6u * 4194240 ? 4194240u : 32u * 8160));
        memset(buf, 0xED, *got);
        for (size_t y = 0; y < *got / 8160; y++) {
            buf[8160*y] = (uint8_t)(h->cursor / 8160 + y);
            buf[8160*y + 8159] = 123;
        }
    }
    h->cursor += *got;
    if (h->early_end || h->cursor == 3116u * 8160) return SC6012U_ERR_END_OF_PAGE;
    return SC6012U_OK;
}

static const sc6012u_scan_params_t color = { .mode = SC6012U_MODE_RGB };

static void test_duplex(void) {
    for (uint8_t side = 0; side < 2; side++) {
        sc6012u_handle_t h = {
            .side = side, .header = {side,0,30,1, 0x0A,0xA0,0x0C,0x2C, 0,0,0x1F,0xE0,
                0x80,5,0,200,0,200,0,0,0,58,0,0,0,0,0x0A,0x20,0,64}
        };
        sc6012u_page_t p;
        assert(sc6012u_read_page(&h, side, &color, &p) == SC6012U_OK);
        assert(h.info_reads == 2 && h.payload_reads == 7);
        assert(p.info.width == 2592 && p.info.lines == 3116 && p.row_bytes == 7776);
        assert(p.info.columns == 2720 && p.info.gap == 64 && p.info.dpi_x == 200);
        assert(p.received_bytes == 8160u * 3116 && p.received_bytes == p.info.total_bytes);
        for (int y = 0; y < p.info.lines; y++) {
            assert(p.pixels[y*p.row_bytes] == (uint8_t)y);
            assert(p.pixels[(y+1)*p.row_bytes - 1] == 123);
        }
        free(p.pixels);
    }
}

static void test_planes(void) {
    const uint8_t raw[] = {1,3,5,2,4,6,0,0,0, 11,13,15,12,14,16,0,0,0, 21,23,25,22,24,26};
    const uint8_t rgb[] = {1,11,21,2,12,22,3,13,23,4,14,24,5,15,25,6,16,26};
    sc6012u_handle_t h = { .header = {0,0,30,1,0,8,0,1,0,0,0,24,[27]=6,[29]=1}, .wire = raw };
    sc6012u_page_t p;
    assert(sc6012u_read_page(&h, 0, &color, &p) == SC6012U_OK);
    assert(p.row_bytes == sizeof(rgb) && !memcmp(rgb, p.pixels, sizeof(rgb)));
    free(p.pixels);
}

static void test_gray_and_bw(void) {
    const uint8_t wire[] = {0,100,200,127,128,255,1,2,3,0,0,0};
    const uint8_t gray[] = {0,127,1,100,128,2,200,255,3};
    sc6012u_handle_t h = { .header = {0,0,30,1,0,12,0,1,0,0,0,12,[27]=9}, .wire = wire };
    sc6012u_handle_t copy = h;
    sc6012u_page_t p;
    sc6012u_scan_params_t params = {.mode = SC6012U_MODE_GRAY};
    assert(sc6012u_read_page(&h, 0, &params, &p) == SC6012U_OK);
    assert(p.row_bytes == sizeof(gray) && !memcmp(gray, p.pixels, sizeof(gray)));
    free(p.pixels);
    params.mode = SC6012U_MODE_BW;
    params.threshold = 128;
    assert(sc6012u_read_page(&copy, 0, &params, &p) == SC6012U_OK);
    assert(p.row_bytes == 2 && p.pixels[0] == 0xF4 && p.pixels[1] == 0x80);
    free(p.pixels);
}

static void reject(sc6012u_handle_t h, int error) {
    sc6012u_page_t p;
    assert(sc6012u_read_page(&h, 0, &color, &p) == error);
    assert(!p.pixels);
    if (error == SC6012U_ERR_IMAGE_INFO) assert(!h.payload_reads);
}

static void test_linear_and_errors(void) {
    const uint8_t wire[] = {1,2,3,99,4,5,6,98};
    sc6012u_handle_t h = { .header = {0,0,12,0,0,1,0,2,0,0,0,4}, .wire = wire, .short_block = true };
    sc6012u_handle_t good = h;
    sc6012u_page_t p;
    assert(sc6012u_read_page(&good, 0, &color, &p) == 0);
    assert(good.info_reads == 1 && good.payload_reads == 2 && p.row_bytes == 3);
    assert(!memcmp(p.pixels, (uint8_t[]){1,2,3,4,5,6}, 6));
    free(p.pixels);
    sc6012u_handle_t bad = h;
    bad.early_end = true; reject(bad, SC6012U_ERR_INCOMPLETE);
    bad = h; bad.misaligned = true; reject(bad, SC6012U_ERR_INCOMPLETE);
    bad = h; bad.zero_read = true; reject(bad, SC6012U_ERR_INCOMPLETE);
    bad = h; bad.fail = true; reject(bad, SC6012U_ERR_IO);
    bad = h; bad.short_header = true; reject(bad, SC6012U_ERR_IMAGE_INFO);
    bad = h; bad.header[0] = 1; reject(bad, SC6012U_ERR_IMAGE_INFO);
    bad = h; bad.header[3] = 2; reject(bad, SC6012U_ERR_IMAGE_INFO);
    bad = h; bad.header[7] = 0; reject(bad, SC6012U_ERR_IMAGE_INFO);
    bad = h; bad.header[8] = 255; reject(bad, SC6012U_ERR_IMAGE_INFO);
    bad = h; bad.header[3] = 1; bad.short_extension = true; reject(bad, SC6012U_ERR_IMAGE_INFO);
    bad.short_extension = false; bad.header[27] = 3; reject(bad, SC6012U_ERR_IMAGE_INFO);
}

int main(void) {
    test_duplex();
    test_planes();
    test_gray_and_bw();
    test_linear_and_errors();
    puts("PASS: duplex, RGB planes, gray, BW, block boundaries, malformed data and early EOM");
}
