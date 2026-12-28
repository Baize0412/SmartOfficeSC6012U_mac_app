#include "../CUSBDriver/sc6012u_usb.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <assert.h>

static void cli_log(const char *msg, void *ctx) {
    (void)ctx;
    fprintf(stderr, "%s\n", msg);
}

static int run_selftest(void) {
    printf("=== Plustek SmartOffice SC6012U (29AU) 协议自检 ===\n");

    // 1. Verify 22-byte CBW structure against ScanAPI_x64.dll @ 0x180013138..0x180013380
    uint8_t cdb_req_sense[12] = { 0x03, 0, 0, 0, 0x0E, 0, 0, 0, 0, 0, 0, 0 };
    uint8_t cbw[SC6012U_CBW_SIZE];
    sc6012u_build_cbw(cbw, cdb_req_sense, true, 0x08070605);
    assert(cbw[0] == 0x16);
    assert(cbw[1] == 'U' && cbw[2] == 'S' && cbw[3] == 'B' && cbw[4] == 'C');
    assert(cbw[5] == 0x05 && cbw[6] == 0x06 && cbw[7] == 0x07 && cbw[8] == 0x08);
    assert(cbw[9] == 0x80);
    assert(cbw[10] == 0x03 && cbw[14] == 0x0E);
    printf("[PASS] 22-byte USBC CBW 格式校验通过\n");

    // 2. Verify SET WINDOW Simplex (58 bytes = 0x3A)
    sc6012u_scan_params_t p;
    memset(&p, 0, sizeof(p));
    p.dpi_x = 300;
    p.dpi_y = 300;
    p.x_300 = 0;
    p.y_300 = 0;
    p.width_300 = 2482;   // A4 portrait width @ 300 DPI
    p.height_300 = 3508;  // A4 portrait height @ 300 DPI
    p.mode = SC6012U_MODE_RGB;
    p.bits_per_pixel = 8;
    p.duplex = false;
    p.brightness = 128;
    p.contrast = 128;
    p.threshold = 128;
    p.dropout = SC6012U_DROPOUT_NONE;

    uint8_t buf[128];
    size_t len = sc6012u_build_set_window_payload(&p, buf, sizeof(buf));
    assert(len == 0x3A); // 8 + 50
    assert(buf[6] == 0x00 && buf[7] == 0x32);
    assert(buf[8] == 0x00); // Window ID 0
    assert(buf[10] == 0x01 && buf[11] == 0x2C); // 300 DPI BE
    assert(buf[12] == 0x01 && buf[13] == 0x2C); // 300 DPI BE
    assert(buf[8 + 25] == 0x05); // RGB
    assert(buf[8 + 26] == 0x08); // 8 bpp
    assert(buf[8 + 43] == 0x00); // Front side, no dropout
    printf("[PASS] SET WINDOW 单面 (58B / 0x3A) 窗口描述符校验通过\n");

    // 3. Verify SET WINDOW Duplex (108 bytes = 0x6C) with Red dropout
    p.duplex = true;
    p.mode = SC6012U_MODE_GRAY;
    p.dropout = SC6012U_DROPOUT_RED;
    len = sc6012u_build_set_window_payload(&p, buf, sizeof(buf));
    assert(len == 0x6C); // 8 + 50 + 50
    assert(buf[8 + 0] == 0x00);         // Front window ID 0
    assert(buf[8 + 43] == 0x20);        // Red dropout, front
    assert(buf[8 + 50 + 0] == 0x01);    // Back window ID 1
    assert(buf[8 + 50 + 43] == 0x21);   // Red dropout + back-side bit 0
    printf("[PASS] SET WINDOW 双面 (108B / 0x6C) + 背面标志/滤色校验通过\n");

    // 3b. Verify ADF mode payloads (single-sheet vs continuous)
    uint8_t adf_single[4] = {0}, adf_cont[4] = {0};
    sc6012u_build_adf_mode_payload(true, adf_single);
    sc6012u_build_adf_mode_payload(false, adf_cont);
    assert(adf_single[0] == 0x34 && adf_single[1] == 0x00 && adf_single[2] == 0x00 && adf_single[3] == 0x01);
    assert(adf_cont[0] == 0x36 && adf_cont[1] == 0x00 && adf_cont[2] == 0x00 && adf_cont[3] == 0x00);
    printf("[PASS] ADF 模式指令 (单张 34 00 00 01 / 连续进纸 36 00 00 00) 校验通过\n");

    // 3c. Verify continuous per-sheet buffer release CDB (SEND 0x2A/0x80/0xA2, len=2)
    uint8_t rel_cdb[12] = {0};
    sc6012u_build_release_page_cdb(rel_cdb);
    assert(rel_cdb[0] == 0x2A && rel_cdb[2] == 0x80 && rel_cdb[4] == 0xA2 && rel_cdb[8] == 0x02);
    printf("[PASS] 连续进纸单页释放指令 (SEND 0x2A/0x80/0xA2 len=2) 校验通过\n");

    // 4. Verify IOKit USB scanner presence query doesn't crash
    bool present = sc6012u_is_device_present();
    printf("[INFO] IOKit USB 探测 (VID=0x%04X, PID=0x%04X): %s\n",
           SC6012U_VID, SC6012U_PID, present ? "已连接" : "未连接 (请插入扫描仪 USB 线)");

    printf("=== 所有协议自检项均已通过 ===\n");
    return 0;
}

static int run_probe(void) {
    sc6012u_handle_t *h = sc6012u_create();
    sc6012u_set_log_callback(h, cli_log, NULL);

    if (sc6012u_open(h) != SC6012U_OK) {
        fprintf(stderr, "无法打开 Plustek SmartOffice SC6012U (VID=0x07B3, PID=0x0E10/0x0E32)。\n");
        sc6012u_destroy(h);
        return 1;
    }

    sc6012u_device_info_t info;
    if (sc6012u_inquiry(h, &info) == SC6012U_OK) {
        printf("设备已连接:\n");
        printf("  厂商: %s\n", info.vendor[0] ? info.vendor : "Plustek");
        printf("  型号: %s\n", info.product[0] ? info.product : "SmartOffice SC6012U");
        printf("  固件: %s\n", info.firmware[0] ? info.firmware : "Unknown");
        printf("  USB 管道: BulkIN=#%u (%uB), BulkOUT=#%u (%uB), IntIN=#%u\n",
               info.pipe_bulk_in, info.max_packet_in,
               info.pipe_bulk_out, info.max_packet_out,
               info.pipe_int_in);
    }

    sc6012u_hw_status_t st;
    if (sc6012u_read_paper_sensor(h, &st) == SC6012U_OK) {
        printf("  ADF 纸张传感器: %s\n", st.paper_present ? "有纸" : "无纸");
    }

    uint16_t code = 0;
    if (sc6012u_read_device_status(h, &code) == SC6012U_OK) {
        printf("  硬件状态码: 0x%04X\n", code);
    }

    sc6012u_destroy(h);
    return 0;
}

static int run_eject(void) {
    sc6012u_handle_t *h = sc6012u_create();
    sc6012u_set_log_callback(h, cli_log, NULL);
    if (sc6012u_open(h) != SC6012U_OK) {
        fprintf(stderr, "未检测到设备。\n");
        sc6012u_destroy(h);
        return 1;
    }
    int rc = sc6012u_eject_paper(h);
    printf("退纸指令执行结果: %d\n", rc);
    sc6012u_destroy(h);
    return rc == SC6012U_OK ? 0 : 1;
}

static bool write_pnm(const char *path, const sc6012u_page_t *page, sc6012u_color_mode_t mode) {
    FILE *fp = fopen(path, "wb");
    if (!fp) return false;
    const char *magic = mode == SC6012U_MODE_RGB ? "P6" : mode == SC6012U_MODE_GRAY ? "P5" : "P4";
    bool ok = fprintf(fp, "%s\n%u %u\n%s", magic, page->info.width, page->info.lines,
                      mode == SC6012U_MODE_BW ? "" : "255\n") > 0;
    ok = ok && fwrite(page->pixels, page->row_bytes, page->info.lines, fp) == page->info.lines;
    return fclose(fp) == 0 && ok;
}

static int run_scan(int argc, char **argv) {
    int dpi = 200;
    sc6012u_color_mode_t mode = SC6012U_MODE_RGB;
    bool duplex = false;
    bool continuous = false;
    int max_sheets = 0; // 0 = unlimited when continuous, else 1
    const char *out_prefix = "scan_page";

    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--dpi") == 0 && i + 1 < argc) {
            dpi = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--mode") == 0 && i + 1 < argc) {
            const char *m = argv[++i];
            if (strcmp(m, "gray") == 0) mode = SC6012U_MODE_GRAY;
            else if (strcmp(m, "bw") == 0) mode = SC6012U_MODE_BW;
            else mode = SC6012U_MODE_RGB;
        } else if (strcmp(argv[i], "--duplex") == 0) {
            duplex = true;
        } else if (strcmp(argv[i], "--continuous") == 0) {
            continuous = true;
        } else if (strcmp(argv[i], "--max-sheets") == 0 && i + 1 < argc) {
            max_sheets = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--out") == 0 && i + 1 < argc) {
            out_prefix = argv[++i];
        }
    }

    sc6012u_handle_t *h = sc6012u_create();
    sc6012u_set_log_callback(h, cli_log, NULL);
    if (sc6012u_open(h) != SC6012U_OK) {
        fprintf(stderr, "无法打开 SC6012U 设备。\n");
        sc6012u_destroy(h);
        return 1;
    }

    sc6012u_scan_params_t p;
    memset(&p, 0, sizeof(p));
    p.dpi_x = (uint16_t)dpi;
    p.dpi_y = (uint16_t)dpi;
    p.width_300 = 2482;
    p.height_300 = 3508;
    p.mode = mode;
    p.bits_per_pixel = (mode == SC6012U_MODE_BW) ? 1 : 8;
    p.duplex = duplex;
    p.brightness = 128;
    p.contrast = 128;
    p.threshold = 128;
    p.continuous = continuous;

    int rc = sc6012u_set_window(h, &p);
    if (rc != SC6012U_OK) {
        fprintf(stderr, "SET WINDOW 失败: %d\n", rc);
        sc6012u_destroy(h);
        return 1;
    }

    rc = sc6012u_start_scan(h, duplex);
    if (rc != SC6012U_OK) {
        fprintf(stderr, "START SCAN 失败: %d\n", rc);
        sc6012u_destroy(h);
        return 1;
    }

    int sheet = 0;
    int sides = duplex ? 2 : 1;
    while (true) {
        sheet++;
        rc = sc6012u_wait_scan_ready(h, 30000);
        if (rc == SC6012U_ERR_NO_PAPER && sheet > 1) {
            printf("连续扫描完成，共扫描 %d 张纸。\n", sheet - 1);
            rc = SC6012U_OK;
            break;
        }
        if (rc != SC6012U_OK) {
            fprintf(stderr, "第 %d 张等待扫描仪就绪失败: %d\n", sheet, rc);
            break;
        }
        for (int side = 0; rc == SC6012U_OK && side < sides; side++) {
            sc6012u_page_t page;
            rc = sc6012u_read_page(h, (uint8_t)side, &p, &page);
            if (rc != SC6012U_OK) {
                fprintf(stderr, "第 %d 张第 %d 面读取失败: %d (%zu/%zu 字节)\n", sheet, side + 1, rc,
                        page.received_bytes, page.info.total_bytes);
                break;
            }
            char fname[1024];
            const char *ext = mode == SC6012U_MODE_RGB ? "ppm" : mode == SC6012U_MODE_GRAY ? "pgm" : "pbm";
            int n = snprintf(fname, sizeof(fname), "%s_s%03d_side%d.%s", out_prefix, sheet, side + 1, ext);
            if (n < 0 || (size_t)n >= sizeof(fname) || !write_pnm(fname, &page, mode)) {
                fprintf(stderr, "第 %d 张第 %d 面文件写入失败\n", sheet, side + 1);
                rc = SC6012U_ERR_IO;
            } else {
                printf("已保存: %s (%u×%u, USB 接收 %zu 字节)\n", fname, page.info.width,
                       page.info.lines, page.received_bytes);
            }
            free(page.pixels);
        }
        if (rc != SC6012U_OK) break;
        if (!continuous) break;
        rc = sc6012u_release_page(h);
        if (rc == SC6012U_ERR_NO_PAPER) {
            printf("连续扫描完成，共扫描 %d 张纸。\n", sheet);
            rc = SC6012U_OK;
            break;
        }
        if (rc != SC6012U_OK) {
            fprintf(stderr, "第 %d 张释放缓存失败: %d\n", sheet, rc);
            break;
        }
        if (max_sheets > 0 && sheet >= max_sheets) {
            printf("已达到最大测试张数 (%d 张)，停止连续进纸。\n", max_sheets);
            break;
        }
    }

    int eject_rc = sc6012u_eject_paper(h);
    sc6012u_destroy(h);
    return rc == SC6012U_OK && eject_rc == SC6012U_OK ? 0 : 1;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        printf("用法: %s <selftest | probe | eject | scan [--dpi 200] [--mode color|gray|bw] [--duplex] [--out prefix]>\n", argv[0]);
        return 0;
    }
    if (strcmp(argv[1], "selftest") == 0) return run_selftest();
    if (strcmp(argv[1], "probe") == 0) return run_probe();
    if (strcmp(argv[1], "eject") == 0) return run_eject();
    if (strcmp(argv[1], "scan") == 0) return run_scan(argc, argv);
    fprintf(stderr, "未知命令: %s\n", argv[1]);
    return 1;
}
