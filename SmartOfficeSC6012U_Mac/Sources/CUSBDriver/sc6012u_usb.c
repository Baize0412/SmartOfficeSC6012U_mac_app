#include "sc6012u_usb.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <unistd.h>
#include <time.h>

struct sc6012u_handle {
    IOUSBDeviceInterface300    **dev;
    IOUSBInterfaceInterface300 **intf;
    bool                         is_open;
    uint8_t                      pipe_bulk_in;
    uint8_t                      pipe_bulk_out;
    uint8_t                      pipe_int_in;
    uint16_t                     max_packet_in;
    uint16_t                     max_packet_out;
    uint32_t                     tag_counter;
    uint8_t                      last_sense[SC6012U_SENSE_SIZE];
    uint8_t                      rx_stash[1024];
    uint32_t                     rx_stash_len;
    sc6012u_device_info_t        info;
    sc6012u_log_cb_t             log_cb;
    void                        *log_ctx;
};

static void drv_log(sc6012u_handle_t *h, const char *fmt, ...) {
    if (!h || !h->log_cb) return;
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    h->log_cb(buf, h->log_ctx);
}

static void drv_log_hex(sc6012u_handle_t *h, const char *prefix, const uint8_t *data, size_t len) {
    if (!h || !h->log_cb) return;
    char buf[1024];
    size_t pos = (size_t)snprintf(buf, sizeof(buf), "%s (%zuB): ", prefix, len);
    size_t show = len < 32 ? len : 32;
    for (size_t i = 0; i < show && pos + 4 < sizeof(buf); i++) {
        pos += (size_t)snprintf(buf + pos, sizeof(buf) - pos, "%02X ", data[i]);
    }
    if (len > show && pos + 5 < sizeof(buf)) {
        snprintf(buf + pos, sizeof(buf) - pos, "...");
    }
    h->log_cb(buf, h->log_ctx);
}

static inline void put_be16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)((v >> 8) & 0xFF);
    p[1] = (uint8_t)(v & 0xFF);
}

static inline void put_be24(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)((v >> 16) & 0xFF);
    p[1] = (uint8_t)((v >> 8) & 0xFF);
    p[2] = (uint8_t)(v & 0xFF);
}

static inline void put_be32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)((v >> 24) & 0xFF);
    p[1] = (uint8_t)((v >> 16) & 0xFF);
    p[2] = (uint8_t)((v >> 8) & 0xFF);
    p[3] = (uint8_t)(v & 0xFF);
}

static inline uint16_t get_be16(const uint8_t *p) {
    return (uint16_t)(((uint16_t)p[0] << 8) | p[1]);
}

sc6012u_handle_t *sc6012u_create(void) {
    sc6012u_handle_t *h = (sc6012u_handle_t *)calloc(1, sizeof(sc6012u_handle_t));
    if (h) {
        h->tag_counter = 0x08070605;
        h->info.vid = SC6012U_VID;
        h->info.pid = SC6012U_PID;
    }
    return h;
}

void sc6012u_destroy(sc6012u_handle_t *h) {
    if (!h) return;
    sc6012u_close(h);
    free(h);
}

void sc6012u_set_log_callback(sc6012u_handle_t *h, sc6012u_log_cb_t cb, void *ctx) {
    if (!h) return;
    h->log_cb = cb;
    h->log_ctx = ctx;
}

static const uint16_t kSupportedPIDs[] = {
    0x0E10, // 291U (SmartOffice SC6012U)
    0x0E32, // 29AU (SmartOffice SC6012U)
    0x0E11, // 292U
    0x0E0A, 0x0E0D, 0x0E18, 0x0E1A, 0x0E1B, 0x0E1C, 0x0E20, 0x0E24, 0x0E26
};

static io_service_t find_sc6012u_service(uint16_t *out_pid) {
    for (size_t i = 0; i < sizeof(kSupportedPIDs) / sizeof(kSupportedPIDs[0]); i++) {
        CFMutableDictionaryRef matching = IOServiceMatching(kIOUSBDeviceClassName);
        if (!matching) continue;

        SInt32 vid = SC6012U_VID;
        SInt32 pid = kSupportedPIDs[i];
        CFNumberRef vidNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &vid);
        CFNumberRef pidNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &pid);
        CFDictionarySetValue(matching, CFSTR(kUSBVendorID), vidNum);
        CFDictionarySetValue(matching, CFSTR(kUSBProductID), pidNum);
        CFRelease(vidNum);
        CFRelease(pidNum);

        io_iterator_t iter = IO_OBJECT_NULL;
        kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter);
        if (kr != KERN_SUCCESS || iter == IO_OBJECT_NULL) {
            continue;
        }

        io_service_t service = IOIteratorNext(iter);
        IOObjectRelease(iter);
        if (service != IO_OBJECT_NULL) {
            if (out_pid) *out_pid = kSupportedPIDs[i];
            return service;
        }
    }
    return IO_OBJECT_NULL;
}

bool sc6012u_is_device_present(void) {
    io_service_t svc = find_sc6012u_service(NULL);
    if (svc != IO_OBJECT_NULL) {
        IOObjectRelease(svc);
        return true;
    }
    return false;
}

static int open_first_interface(sc6012u_handle_t *h) {
    IOUSBFindInterfaceRequest req;
    req.bInterfaceClass    = kIOUSBFindInterfaceDontCare;
    req.bInterfaceSubClass = kIOUSBFindInterfaceDontCare;
    req.bInterfaceProtocol = kIOUSBFindInterfaceDontCare;
    req.bAlternateSetting  = kIOUSBFindInterfaceDontCare;

    io_iterator_t intf_iter = IO_OBJECT_NULL;
    IOReturn kr = (*h->dev)->CreateInterfaceIterator(h->dev, &req, &intf_iter);
    if (kr != kIOReturnSuccess || intf_iter == IO_OBJECT_NULL) {
        drv_log(h, "[USB] CreateInterfaceIterator 失败: 0x%08x", kr);
        return SC6012U_ERR_OPEN;
    }

    io_service_t usb_intf = IOIteratorNext(intf_iter);
    IOObjectRelease(intf_iter);
    if (usb_intf == IO_OBJECT_NULL) {
        drv_log(h, "[USB] 未找到可用 USB 接口");
        return SC6012U_ERR_OPEN;
    }

    IOCFPlugInInterface **plug = NULL;
    SInt32 score = 0;
    kr = IOCreatePlugInInterfaceForService(usb_intf,
                                           kIOUSBInterfaceUserClientTypeID,
                                           kIOCFPlugInInterfaceID,
                                           &plug, &score);
    IOObjectRelease(usb_intf);
    if (kr != kIOReturnSuccess || !plug) {
        drv_log(h, "[USB] IOCreatePlugInInterfaceForService (Interface) 失败: 0x%08x", kr);
        return SC6012U_ERR_OPEN;
    }

    HRESULT res = (*plug)->QueryInterface(plug,
                                          CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID300),
                                          (LPVOID *)&h->intf);
    (*plug)->Release(plug);
    if (res != 0 || !h->intf) {
        drv_log(h, "[USB] QueryInterface(IOUSBInterfaceInterface300) 失败: 0x%08x", (unsigned)res);
        return SC6012U_ERR_OPEN;
    }

    kr = (*h->intf)->USBInterfaceOpen(h->intf);
    if (kr != kIOReturnSuccess) {
        drv_log(h, "[USB] USBInterfaceOpen 失败: 0x%08x (可能被其他程序占用)", kr);
        (*h->intf)->Release(h->intf);
        h->intf = NULL;
        return SC6012U_ERR_OPEN;
    }

    UInt8 num_endpoints = 0;
    kr = (*h->intf)->GetNumEndpoints(h->intf, &num_endpoints);
    if (kr != kIOReturnSuccess) {
        drv_log(h, "[USB] GetNumEndpoints 失败: 0x%08x", kr);
        return SC6012U_ERR_OPEN;
    }

    h->pipe_bulk_in = 0;
    h->pipe_bulk_out = 0;
    h->pipe_int_in = 0;

    for (UInt8 pipe = 1; pipe <= num_endpoints; pipe++) {
        UInt8 direction = 0, number = 0, transfer_type = 0, interval = 0;
        UInt16 max_pkt = 0;
        if ((*h->intf)->GetPipeProperties(h->intf, pipe, &direction, &number,
                                          &transfer_type, &max_pkt, &interval) == kIOReturnSuccess) {
            drv_log(h, "[USB] Pipe #%u: dir=%s ep=0x%02x type=%u maxPkt=%u",
                    pipe, direction == kUSBIn ? "IN" : "OUT", number, transfer_type, max_pkt);
            if (transfer_type == kUSBBulk && direction == kUSBIn && h->pipe_bulk_in == 0) {
                h->pipe_bulk_in = pipe;
                h->max_packet_in = max_pkt;
            } else if (transfer_type == kUSBBulk && direction == kUSBOut && h->pipe_bulk_out == 0) {
                h->pipe_bulk_out = pipe;
                h->max_packet_out = max_pkt;
            } else if (transfer_type == kUSBInterrupt && direction == kUSBIn && h->pipe_int_in == 0) {
                h->pipe_int_in = pipe;
            }
        }
    }

    if (h->pipe_bulk_in == 0 || h->pipe_bulk_out == 0) {
        drv_log(h, "[USB] 未找到 Bulk IN/OUT 端点 (in=%u, out=%u)", h->pipe_bulk_in, h->pipe_bulk_out);
        (*h->intf)->USBInterfaceClose(h->intf);
        (*h->intf)->Release(h->intf);
        h->intf = NULL;
        return SC6012U_ERR_OPEN;
    }

    h->info.pipe_bulk_in = h->pipe_bulk_in;
    h->info.pipe_bulk_out = h->pipe_bulk_out;
    h->info.pipe_int_in = h->pipe_int_in;
    h->info.max_packet_in = h->max_packet_in;
    h->info.max_packet_out = h->max_packet_out;
    return SC6012U_OK;
}

int sc6012u_open(sc6012u_handle_t *h) {
    if (!h) return SC6012U_ERR_PARAM;
    if (h->is_open) return SC6012U_OK;

    uint16_t found_pid = 0;
    io_service_t svc = find_sc6012u_service(&found_pid);
    if (svc == IO_OBJECT_NULL) {
        drv_log(h, "[USB] 未检测到 Plustek SmartOffice SC6012U (VID=0x%04X, PID=0x0E10/0x0E32)",
                SC6012U_VID);
        return SC6012U_ERR_NO_DEVICE;
    }
    h->info.pid = found_pid;
    drv_log(h, "[USB] 发现 Plustek 扫描仪 VID=0x%04X PID=0x%04X", SC6012U_VID, found_pid);

    IOCFPlugInInterface **plug = NULL;
    SInt32 score = 0;
    kern_return_t kr = IOCreatePlugInInterfaceForService(svc,
                                                         kIOUSBDeviceUserClientTypeID,
                                                         kIOCFPlugInInterfaceID,
                                                         &plug, &score);
    IOObjectRelease(svc);
    if (kr != KERN_SUCCESS || !plug) {
        drv_log(h, "[USB] 创建 USB 设备插件接口失败: 0x%08x", kr);
        return SC6012U_ERR_OPEN;
    }

    HRESULT res = (*plug)->QueryInterface(plug,
                                          CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID300),
                                          (LPVOID *)&h->dev);
    (*plug)->Release(plug);
    if (res != 0 || !h->dev) {
        drv_log(h, "[USB] QueryInterface(IOUSBDeviceInterface300) 失败");
        return SC6012U_ERR_OPEN;
    }

    IOReturn ior = (*h->dev)->USBDeviceOpen(h->dev);
    if (ior == kIOReturnExclusiveAccess) {
        drv_log(h, "[USB] 设备被其他进程占用，尝试 USBDeviceOpenSeize...");
        ior = (*h->dev)->USBDeviceOpenSeize(h->dev);
    }
    if (ior != kIOReturnSuccess) {
        drv_log(h, "[USB] USBDeviceOpen 失败: 0x%08x", ior);
        (*h->dev)->Release(h->dev);
        h->dev = NULL;
        return SC6012U_ERR_OPEN;
    }

    // Configure device to first configuration only if needed
    IOUSBConfigurationDescriptorPtr cfg = NULL;
    if ((*h->dev)->GetConfigurationDescriptorPtr(h->dev, 0, &cfg) == kIOReturnSuccess && cfg) {
        UInt8 cur_cfg = 0;
        if ((*h->dev)->GetConfiguration(h->dev, &cur_cfg) != kIOReturnSuccess || cur_cfg != cfg->bConfigurationValue) {
            (*h->dev)->SetConfiguration(h->dev, cfg->bConfigurationValue);
        }
    }

    int rc = open_first_interface(h);
    if (rc != SC6012U_OK) {
        (*h->dev)->USBDeviceClose(h->dev);
        (*h->dev)->Release(h->dev);
        h->dev = NULL;
        return rc;
    }

    h->rx_stash_len = 0;
    h->is_open = true;
    h->info.connected = true;
    drv_log(h, "[USB] 已成功打开 SmartOffice SC6012U (BulkIN=#%u, BulkOUT=#%u, IntIN=#%u)",
            h->pipe_bulk_in, h->pipe_bulk_out, h->pipe_int_in);
    return SC6012U_OK;
}

void sc6012u_close(sc6012u_handle_t *h) {
    if (!h) return;
    h->rx_stash_len = 0;
    if (h->intf) {
        (*h->intf)->USBInterfaceClose(h->intf);
        (*h->intf)->Release(h->intf);
        h->intf = NULL;
    }
    if (h->dev) {
        (*h->dev)->USBDeviceClose(h->dev);
        (*h->dev)->Release(h->dev);
        h->dev = NULL;
    }
    h->is_open = false;
    h->info.connected = false;
}

bool sc6012u_is_open(sc6012u_handle_t *h) {
    return h && h->is_open;
}

int sc6012u_get_device_info(sc6012u_handle_t *h, sc6012u_device_info_t *out_info) {
    if (!h || !out_info) return SC6012U_ERR_PARAM;
    *out_info = h->info;
    return SC6012U_OK;
}

// Reverse-engineered from ScanAPI_x64.dll @ 0x18000e720:
// IOCTL_SEND_USB_REQUEST with IO_BLOCK_EX: bRequest=0x66, bmRequestType=0x50
int sc6012u_usb_vendor_reset(sc6012u_handle_t *h) {
    if (!h || !h->is_open || !h->dev) return SC6012U_ERR_NO_DEVICE;

    IOUSBDevRequestTO req;
    memset(&req, 0, sizeof(req));
    req.bmRequestType = 0x50;
    req.bRequest = 0x66;
    req.wValue = 0;
    req.wIndex = 0;
    req.wLength = 0;
    req.pData = NULL;
    req.noDataTimeout = 2000;
    req.completionTimeout = 5000;

    IOReturn kr = (*h->dev)->DeviceRequestTO(h->dev, &req);
    drv_log(h, "[USB] Vendor Reset (bmReq=0x50, bReq=0x66) -> 0x%08x", kr);

    h->rx_stash_len = 0;
    if (h->intf) {
        (*h->intf)->ClearPipeStallBothEnds(h->intf, h->pipe_bulk_in);
        (*h->intf)->ClearPipeStallBothEnds(h->intf, h->pipe_bulk_out);
    }
    return (kr == kIOReturnSuccess) ? SC6012U_OK : SC6012U_ERR_IO;
}

static int bulk_write(sc6012u_handle_t *h, const uint8_t *buf, uint32_t len, uint32_t timeout_ms) {
    uint32_t sent = 0;
    while (sent < len) {
        uint32_t chunk = len - sent;
        if (chunk > SC6012U_MAX_BULK_CHUNK) chunk = SC6012U_MAX_BULK_CHUNK;
        IOReturn kr = (*h->intf)->WritePipeTO(h->intf, h->pipe_bulk_out,
                                              (void *)(buf + sent), chunk,
                                              timeout_ms, timeout_ms);
        if (kr != kIOReturnSuccess) {
            drv_log(h, "[USB] WritePipeTO 失败: 0x%08x (len=%u)", kr, chunk);
            (*h->intf)->ClearPipeStallBothEnds(h->intf, h->pipe_bulk_out);
            return SC6012U_ERR_IO;
        }
        sent += chunk;
    }
    return SC6012U_OK;
}

static int bulk_read(sc6012u_handle_t *h, uint8_t *buf, uint32_t *io_len, uint32_t timeout_ms) {
    uint32_t want = *io_len;
    uint32_t got_total = 0;
    uint32_t max_pkt = h->max_packet_in ? (uint32_t)h->max_packet_in : 512u;
    if (max_pkt > 1024u) max_pkt = 1024u;

    // First drain any trailing bytes coalesced into an earlier short Bulk-IN packet
    // (e.g. 14B REQUEST SENSE + 10B CSW arriving together as a single 24B USB packet).
    if (h->rx_stash_len > 0 && want > 0) {
        uint32_t take = h->rx_stash_len < want ? h->rx_stash_len : want;
        memcpy(buf, h->rx_stash, take);
        got_total += take;
        if (take < h->rx_stash_len) {
            memmove(h->rx_stash, h->rx_stash + take, h->rx_stash_len - take);
            h->rx_stash_len -= take;
        } else {
            h->rx_stash_len = 0;
        }
        if (got_total == want) {
            *io_len = got_total;
            return SC6012U_OK;
        }
    }

    // For short Bulk-IN reads (< wMaxPacketSize, e.g. 14B REQUEST SENSE, 10B CSW, 8B sensor),
    // always pass a full wMaxPacketSize buffer to ReadPipeTO so macOS xHCI never raises
    // kIOReturnOverrun (0xe00002e8), and stash any coalesced trailing bytes (such as the
    // following 10-byte CSW) instead of discarding them.
    uint32_t remaining = want - got_total;
    if (remaining > 0 && remaining < max_pkt) {
        uint8_t pkt_buf[1024];
        UInt32 chunk = max_pkt;
        IOReturn kr = (*h->intf)->ReadPipeTO(h->intf, h->pipe_bulk_in,
                                             pkt_buf, &chunk,
                                             timeout_ms, timeout_ms);
        if (kr != kIOReturnSuccess && !(kr == kIOReturnOverrun && chunk >= remaining)) {
            drv_log(h, "[USB] ReadPipeTO 失败: 0x%08x (req=%u, got=%u)", kr, remaining, (unsigned)chunk);
            (*h->intf)->ClearPipeStallBothEnds(h->intf, h->pipe_bulk_in);
            h->rx_stash_len = 0;
            *io_len = got_total;
            return SC6012U_ERR_IO;
        }
        uint32_t copy_n = chunk < remaining ? (uint32_t)chunk : remaining;
        memcpy(buf + got_total, pkt_buf, copy_n);
        got_total += copy_n;
        if (chunk > remaining) {
            uint32_t extra = (uint32_t)chunk - remaining;
            if (extra > sizeof(h->rx_stash)) extra = sizeof(h->rx_stash);
            memcpy(h->rx_stash, pkt_buf + remaining, extra);
            h->rx_stash_len = extra;
            drv_log(h, "[USB] 短包合包缓存 %u 字节供下次读取 (want=%u, got=%u)",
                    extra, remaining, (unsigned)chunk);
        }
        *io_len = got_total;
        return SC6012U_OK;
    }

    while (got_total < want) {
        UInt32 chunk = want - got_total;
        if (chunk > SC6012U_MAX_BULK_CHUNK) chunk = SC6012U_MAX_BULK_CHUNK;
        UInt32 req = chunk;
        IOReturn kr = (*h->intf)->ReadPipeTO(h->intf, h->pipe_bulk_in,
                                             buf + got_total, &chunk,
                                             timeout_ms, timeout_ms);
        if (kr != kIOReturnSuccess) {
            if (kr == kIOReturnOverrun && chunk == req) {
                drv_log(h, "[USB] ReadPipeTO Overrun 但已收满请求字节 (req=%u, got=%u)，继续",
                        req, (unsigned)chunk);
                got_total += chunk;
                continue;
            }
            drv_log(h, "[USB] ReadPipeTO 失败: 0x%08x (req=%u, got=%u)", kr, req, (unsigned)chunk);
            (*h->intf)->ClearPipeStallBothEnds(h->intf, h->pipe_bulk_in);
            h->rx_stash_len = 0;
            *io_len = got_total;
            return SC6012U_ERR_IO;
        }
        got_total += chunk;
        if (chunk < req) {
            // Short packet terminates transfer
            break;
        }
    }
    *io_len = got_total;
    return SC6012U_OK;
}

// Exact 22-byte CBW builder matching ScanAPI_x64.dll @ 0x180013138..0x180013380
void sc6012u_build_cbw(uint8_t out_cbw[SC6012U_CBW_SIZE],
                       const uint8_t cdb[12],
                       bool dir_in,
                       uint32_t tag) {
    memset(out_cbw, 0, SC6012U_CBW_SIZE);
    out_cbw[0] = SC6012U_CBW_SIZE; // 0x16
    out_cbw[1] = 'U';
    out_cbw[2] = 'S';
    out_cbw[3] = 'B';
    out_cbw[4] = 'C';
    out_cbw[5] = (uint8_t)(tag & 0xFF);
    out_cbw[6] = (uint8_t)((tag >> 8) & 0xFF);
    out_cbw[7] = (uint8_t)((tag >> 16) & 0xFF);
    out_cbw[8] = (uint8_t)((tag >> 24) & 0xFF);
    out_cbw[9] = dir_in ? 0x80 : 0x00;
    memcpy(out_cbw + 10, cdb, 12);
}

static int scsi_cmd_internal(sc6012u_handle_t *h,
                             const uint8_t cdb[12],
                             bool dir_in,
                             uint8_t *data,
                             uint32_t *data_len,
                             bool allow_sense) {
    if (!h || !h->is_open || !h->intf) return SC6012U_ERR_NO_DEVICE;
    if (h->rx_stash_len > 0) {
        drv_log(h, "[USB] 新 CBW 前清空残留缓存 %u 字节", h->rx_stash_len);
        h->rx_stash_len = 0;
    }

    uint8_t cbw[SC6012U_CBW_SIZE];
    sc6012u_build_cbw(cbw, cdb, dir_in, h->tag_counter);
    drv_log_hex(h, "[SCSI CBW]", cbw, SC6012U_CBW_SIZE);

    if (bulk_write(h, cbw, SC6012U_CBW_SIZE, 5000) != SC6012U_OK) {
        sc6012u_usb_vendor_reset(h);
        return SC6012U_ERR_IO;
    }

    // Data phase
    if (data && data_len && *data_len > 0) {
        if (dir_in) {
            if (bulk_read(h, data, data_len, 15000) != SC6012U_OK) {
                sc6012u_usb_vendor_reset(h);
                return SC6012U_ERR_IO;
            }
            if (cdb[0] != 0x28 || cdb[2] == 0x80) {
                drv_log_hex(h, "[SCSI DATA IN]", data, *data_len);
            }
        } else {
            drv_log_hex(h, "[SCSI DATA OUT]", data, *data_len);
            if (bulk_write(h, data, *data_len, 15000) != SC6012U_OK) {
                sc6012u_usb_vendor_reset(h);
                return SC6012U_ERR_IO;
            }
        }
    }

    // Status phase: 10-byte CSW
    uint8_t csw[SC6012U_CSW_SIZE];
    memset(csw, 0, sizeof(csw));
    uint32_t csw_len = SC6012U_CSW_SIZE;
    if (bulk_read(h, csw, &csw_len, 10000) != SC6012U_OK || csw_len < SC6012U_CSW_SIZE) {
        drv_log(h, "[SCSI CSW] 读取失败 (got=%u)", csw_len);
        return SC6012U_ERR_IO;
    }

    uint8_t status = csw[9];
    if (status != 0) {
        drv_log(h, "[SCSI CSW] opcode=0x%02X status=0x%02X", cdb[0], status);
    }

    // Auto REQUEST SENSE on CHECK CONDITION (status == 1), matching 0x1800134a9
    if (status == 0x01 && allow_sense && cdb[0] != 0x03) {
        uint8_t sense_cdb[12] = { 0x03, 0, 0, 0, SC6012U_SENSE_SIZE, 0, 0, 0, 0, 0, 0, 0 };
        uint32_t sense_len = SC6012U_SENSE_SIZE;
        memset(h->last_sense, 0, SC6012U_SENSE_SIZE);
        int s_rc = scsi_cmd_internal(h, sense_cdb, true, h->last_sense, &sense_len, false);
        if (s_rc != SC6012U_OK || sense_len != SC6012U_SENSE_SIZE) return SC6012U_ERR_IO;
        drv_log_hex(h, "[SCSI SENSE]", h->last_sense, SC6012U_SENSE_SIZE);
        return SC6012U_ERR_CHECK_COND;
    }

    if (status == 0x02) {
        return SC6012U_ERR_BUSY;
    }
    return (status == 0x00) ? SC6012U_OK : SC6012U_ERR_IO;
}

int sc6012u_scsi_cmd(sc6012u_handle_t *h,
                     const uint8_t cdb[12],
                     bool dir_in,
                     uint8_t *data,
                     uint32_t *data_len) {
    return scsi_cmd_internal(h, cdb, dir_in, data, data_len, true);
}

static void trim_ascii(char *dst, size_t dst_sz, const uint8_t *src, size_t src_len) {
    size_t n = src_len < dst_sz - 1 ? src_len : dst_sz - 1;
    memcpy(dst, src, n);
    dst[n] = '\0';
    while (n > 0 && (dst[n - 1] == ' ' || dst[n - 1] == '\0' || dst[n - 1] == '\r' || dst[n - 1] == '\n')) {
        dst[--n] = '\0';
    }
}

// INQUIRY (0x12, 37 bytes = 0x25) matching ScanAPI_x64.dll @ 0x180017e9f
int sc6012u_inquiry(sc6012u_handle_t *h, sc6012u_device_info_t *info) {
    if (!h) return SC6012U_ERR_PARAM;
    uint8_t cdb[12] = { 0x12, 0x00, 0x00, 0x00, 0x25, 0, 0, 0, 0, 0, 0, 0 };
    uint8_t buf[0x25];
    memset(buf, 0, sizeof(buf));
    uint32_t len = sizeof(buf);

    int rc = sc6012u_scsi_cmd(h, cdb, true, buf, &len);
    if (rc != SC6012U_OK) return rc;

    trim_ascii(h->info.vendor, sizeof(h->info.vendor), buf + 8, 8);
    trim_ascii(h->info.product, sizeof(h->info.product), buf + 16, 16);
    trim_ascii(h->info.firmware, sizeof(h->info.firmware), buf + 32, 4);
    drv_log(h, "[INQUIRY] Vendor='%s' Product='%s' FW='%s'",
            h->info.vendor, h->info.product, h->info.firmware);

    if (info) *info = h->info;
    return SC6012U_OK;
}

// Paper sensor query (READ 0x28, dataType=0x80, qualifier=0x83, 8 bytes)
// Exact ADF paper bit from ScanAPI_x64.dll @ 0x180014fc0: testb $0x08, buf[0]
int sc6012u_read_paper_sensor(sc6012u_handle_t *h, sc6012u_hw_status_t *status) {
    if (!h || !status) return SC6012U_ERR_PARAM;
    memset(status, 0, sizeof(*status));

    uint8_t cdb[12] = { 0x28, 0x00, 0x80, 0x00, 0x83, 0x00, 0x00, 0x00, 0x08, 0, 0, 0 };
    uint8_t buf[8];
    memset(buf, 0, sizeof(buf));
    uint32_t len = sizeof(buf);

    int rc = sc6012u_scsi_cmd(h, cdb, true, buf, &len);
    if (rc != SC6012U_OK) return rc;

    memcpy(status->raw_sensor, buf, 8);
    memcpy(status->last_sense, h->last_sense, SC6012U_SENSE_SIZE);

    uint32_t err_word = (uint32_t)buf[4] | ((uint32_t)buf[5] << 8) |
                        ((uint32_t)buf[6] << 16) | ((uint32_t)buf[7] << 24);
    status->error_word    = err_word;
    status->scanner_busy  = (buf[0] & 0x01) != 0;
    status->cover_flag    = (buf[0] & 0x02) != 0;
    status->paper_present = (buf[0] & 0x08) != 0;
    status->ready_pages   = get_be16(buf + 2);
    return SC6012U_OK;
}

// Scanner status / error query (READ 0x28, dataType=0x80, qualifier=0x8b, 4 bytes) @ 0x180015260
int sc6012u_read_device_status(sc6012u_handle_t *h, uint16_t *out_status_code) {
    if (!h || !out_status_code) return SC6012U_ERR_PARAM;
    uint8_t cdb[12] = { 0x28, 0x00, 0x80, 0x00, 0x8b, 0x00, 0x00, 0x00, 0x04, 0, 0, 0 };
    uint8_t buf[4];
    memset(buf, 0, sizeof(buf));
    uint32_t len = sizeof(buf);

    int rc = sc6012u_scsi_cmd(h, cdb, true, buf, &len);
    if (rc != SC6012U_OK) return rc;

    *out_status_code = get_be16(buf + 2);
    if (*out_status_code != 0) {
        drv_log(h, "[STATUS] raw=%02X %02X %02X %02X code=0x%04X", buf[0], buf[1], buf[2], buf[3], *out_status_code);
    }
    return SC6012U_OK;
}

// Exact SEND 0x2A/0xA1 payload builder matching ScanAPI_x64.dll @ 0x1800189af..0x180018af5:
//   Single-sheet: 34 00 00 01 (ADF 0x30 | 0x04, page count = 1)
//   Continuous:   36 00 00 00 (ADF 0x30 | 0x04 | continuous bit 0x02, page count = 0/unlimited)
void sc6012u_build_adf_mode_payload(bool single_sheet, uint8_t out_payload[4]) {
    if (!out_payload) return;
    out_payload[0] = single_sheet ? 0x34 : 0x36;
    out_payload[1] = 0x00;
    out_payload[2] = 0x00;
    out_payload[3] = single_sheet ? 0x01 : 0x00;
}

// Pre-SET WINDOW ADF mode selection (SEND 0x2A, dataType=0x80, qualifier=0x00A1, 4 bytes)
// Reverse-engineered from ScanAPI_x64.dll @ 0x1800189af..0x180018bb9
int sc6012u_set_adf_mode(sc6012u_handle_t *h, bool single_sheet) {
    if (!h) return SC6012U_ERR_PARAM;
    uint8_t cdb[12] = { 0x2A, 0x00, 0x80, 0x00, 0xA1, 0x00, 0x00, 0x00, 0x04, 0, 0, 0 };
    uint8_t payload[4];
    sc6012u_build_adf_mode_payload(single_sheet, payload);

    drv_log(h, "[ADF MODE] SEND 0x2A/0xA1 payload=%02X %02X %02X %02X",
            payload[0], payload[1], payload[2], payload[3]);

    for (int attempt = 0; attempt < 100; attempt++) {
        uint32_t len = sizeof(payload);
        int rc = sc6012u_scsi_cmd(h, cdb, false, payload, &len);
        if (rc != SC6012U_ERR_BUSY) {
            return rc;
        }
        usleep(50000);
    }
    return SC6012U_ERR_BUSY;
}

// Exact SET WINDOW (0x24) payload builder matching ScanAPI_x64.dll @ 0x180018bc0..0x180018e80
size_t sc6012u_build_set_window_payload(const sc6012u_scan_params_t *params,
                                        uint8_t *out_buf,
                                        size_t buf_cap) {
    if (!params || !out_buf) return 0;
    size_t total = SC6012U_WIN_HDR_SIZE + SC6012U_WIN_DESC_SIZE * (params->duplex ? 2 : 1);
    if (buf_cap < total) return 0;

    memset(out_buf, 0, total);
    // 8-byte Window Parameter Header: bytes 6..7 = 0x0032 (50 bytes per descriptor)
    put_be16(out_buf + 6, SC6012U_WIN_DESC_SIZE);

    // Front Window Descriptor (Window ID 0)
    uint8_t *w0 = out_buf + SC6012U_WIN_HDR_SIZE;
    w0[0] = 0x00; // Window ID 0 (Front)
    put_be16(w0 + 2, params->dpi_x);
    put_be16(w0 + 4, params->dpi_y);
    put_be32(w0 + 6, params->x_300);
    put_be32(w0 + 10, params->y_300);
    put_be32(w0 + 14, params->width_300);
    put_be32(w0 + 18, params->height_300);
    w0[22] = params->brightness;
    w0[23] = params->threshold;
    w0[24] = params->contrast;
    w0[25] = (uint8_t)params->mode;
    w0[26] = params->bits_per_pixel;
    // Byte 43: bits 5..7 = color dropout, bit 0 = back-side flag (0 for front)
    w0[43] = (uint8_t)(params->dropout & 0xE0);

    // Duplex Back Window Descriptor (Window ID 1)
    if (params->duplex) {
        uint8_t *w1 = w0 + SC6012U_WIN_DESC_SIZE;
        memcpy(w1, w0, SC6012U_WIN_DESC_SIZE);
        w1[0] = 0x01;       // Window ID 1 (Back)
        w1[43] |= 0x01;     // Back-side flag bit 0
    }
    return total;
}

int sc6012u_set_window(sc6012u_handle_t *h, const sc6012u_scan_params_t *params) {
    if (!h || !params) return SC6012U_ERR_PARAM;

    // Must select ADF mode before SET WINDOW (ScanAPI_x64.dll @ 0x1800189af)
    int mode_rc = sc6012u_set_adf_mode(h, !params->continuous);
    if (mode_rc != SC6012U_OK) {
        drv_log(h, "[SET WINDOW] 警告: SEND 0x2A/0xA1 返回 %d，仍尝试 SET WINDOW", mode_rc);
    }

    uint8_t payload[SC6012U_WIN_HDR_SIZE + SC6012U_WIN_DESC_SIZE * 2];
    // ScanAPI uses gray samples for ADF line art, then thresholds after unpacking.
    sc6012u_scan_params_t window = *params;
    if (window.mode == SC6012U_MODE_BW) {
        window.mode = SC6012U_MODE_GRAY;
        window.bits_per_pixel = 8;
    }
    size_t payload_len = sc6012u_build_set_window_payload(&window, payload, sizeof(payload));
    if (payload_len == 0) return SC6012U_ERR_PARAM;

    uint8_t cdb[12];
    memset(cdb, 0, sizeof(cdb));
    cdb[0] = 0x24; // SET WINDOW
    put_be24(cdb + 6, (uint32_t)payload_len);

    uint32_t len = (uint32_t)payload_len;
    drv_log(h, "[SET WINDOW] %ux%u DPI, (%u,%u %ux%u @300dpi), mode=%d bpp=%u duplex=%d continuous=%d",
            params->dpi_x, params->dpi_y, params->x_300, params->y_300,
            params->width_300, params->height_300, (int)window.mode,
            window.bits_per_pixel, params->duplex ? 1 : 0, params->continuous ? 1 : 0);

    return sc6012u_scsi_cmd(h, cdb, false, payload, &len);
}

// SCAN (0x1B) matching ScanAPI_x64.dll @ 0x1800150a0..0x180015189
int sc6012u_start_scan(sc6012u_handle_t *h, bool duplex) {
    if (!h) return SC6012U_ERR_PARAM;
    uint8_t cdb[12];
    memset(cdb, 0, sizeof(cdb));
    cdb[0] = 0x1B; // SCAN
    cdb[4] = duplex ? 0x02 : 0x01;

    uint8_t win_ids[2] = { 0x00, 0x01 };
    uint32_t len = duplex ? 2 : 1;

    // Retry on BUSY (0x02) every 50ms up to 5000ms (0x1388), exact Windows behavior
    for (int attempt = 0; attempt < 100; attempt++) {
        uint32_t tx_len = len;
        int rc = sc6012u_scsi_cmd(h, cdb, false, win_ids, &tx_len);
        if (rc != SC6012U_ERR_BUSY) {
            return rc;
        }
        usleep(50000);
    }
    return SC6012U_ERR_BUSY;
}

// Post-SCAN wait-ready (READ 0x28, 0x80, 0x83, 8 bytes) matching ScanAPI_x64.dll @ 0x180015e40..0x180016029:
// Ready when (!scanner_busy && ready_pages > 0). Otherwise polls device status (0x28/0x80/0x8b) for
// NO_PAPER (0x0303), PAPER_JAM (0x0307/0x0003), or COVER_OPEN (0x0304).
int sc6012u_wait_scan_ready(sc6012u_handle_t *h, uint32_t timeout_ms) {
    if (!h) return SC6012U_ERR_PARAM;
    uint32_t elapsed = 0;
    int empty_idle_polls = 0;
    while (elapsed < timeout_ms) {
        sc6012u_hw_status_t st;
        int rc = sc6012u_read_paper_sensor(h, &st);
        if (rc != SC6012U_OK) return rc;
        if (!st.scanner_busy && st.ready_pages > 0) {
            drv_log(h, "[WAIT READY] 扫描仪就绪 (elapsed=%ums, ready=%u, sensor=%02X %02X %02X %02X %02X %02X %02X %02X)",
                    elapsed, st.ready_pages,
                    st.raw_sensor[0], st.raw_sensor[1], st.raw_sensor[2], st.raw_sensor[3],
                    st.raw_sensor[4], st.raw_sensor[5], st.raw_sensor[6], st.raw_sensor[7]);
            return SC6012U_OK;
        }
        uint16_t dev_status = 0;
        if (sc6012u_read_device_status(h, &dev_status) == SC6012U_OK) {
            if (dev_status == 0x0303) {
                drv_log(h, "[WAIT READY] 进纸器无纸/连续扫描结束 (status=0x0303, elapsed=%ums)", elapsed);
                return SC6012U_ERR_NO_PAPER;
            }
            if (dev_status == 0x0307) {
                drv_log(h, "[WAIT READY] 检测到卡纸 (status=0x%04X, elapsed=%ums)", dev_status, elapsed);
                return SC6012U_ERR_PAPER_JAM;
            }
            if (dev_status == 0x0304) {
                drv_log(h, "[WAIT READY] 扫描仪上盖打开 (status=0x0304, elapsed=%ums)", elapsed);
                return SC6012U_ERR_COVER_OPEN;
            }
        }
        // Safety fallback: if feeder is idle, has no buffered page, and hopper sensor is empty
        // for 300ms consecutively, treat as normal end-of-stack instead of waiting for 30s timeout.
        if (!st.scanner_busy && st.ready_pages == 0 && !st.paper_present) {
            if (++empty_idle_polls >= 15) {
                drv_log(h, "[WAIT READY] 进纸器空闲且无纸 (elapsed=%ums, sensor=%02X %02X %02X %02X)",
                        elapsed, st.raw_sensor[0], st.raw_sensor[1], st.raw_sensor[2], st.raw_sensor[3]);
                return SC6012U_ERR_NO_PAPER;
            }
        } else {
            empty_idle_polls = 0;
        }
        usleep(20000);
        elapsed += 20;
    }
    drv_log(h, "[WAIT READY] 等待超时 (%ums)", timeout_ms);
    return SC6012U_ERR_BUSY;
}

// READ IMAGE DATA (0x28, dataType=0x00, side=0/1) matching ScanAPI_x64.dll @ 0x180018ec0
int sc6012u_read_image_chunk(sc6012u_handle_t *h,
                             uint8_t side,
                             uint8_t *buf,
                             uint32_t request_len,
                             uint32_t *actual_len) {
    if (!actual_len) return SC6012U_ERR_PARAM;
    *actual_len = 0;
    if (!h || !buf || side > 1 || request_len == 0 || request_len > 0xFFFFFF)
        return SC6012U_ERR_PARAM;

    uint8_t cdb[12];
    memset(cdb, 0, sizeof(cdb));
    cdb[0] = 0x28; // READ
    cdb[2] = 0x00; // Image data
    cdb[5] = side; // 0 = Front, 1 = Back
    put_be24(cdb + 6, request_len);

    uint32_t io_len = request_len;
    int rc = sc6012u_scsi_cmd(h, cdb, true, buf, &io_len);
    if (rc == SC6012U_OK) {
        *actual_len = io_len;
        return SC6012U_OK;
    }

    if (rc == SC6012U_ERR_CHECK_COND) {
        // Matching 0x180018f28: sense[2] & 0x0F == 0 means End-Of-Page / No Sense!
        uint8_t sense_key = h->last_sense[2] & 0x0F;
        if (sense_key == 0x00) {
            *actual_len = io_len;
            return SC6012U_ERR_END_OF_PAGE;
        }
        uint16_t st = 0;
        if (sc6012u_read_device_status(h, &st) == SC6012U_OK) {
            if (st == 0x0101) {
                *actual_len = io_len;
                return SC6012U_ERR_END_OF_PAGE;
            }
            if (st == 0x0307) return SC6012U_ERR_PAPER_JAM;
            if (st == 0x0303) return SC6012U_ERR_NO_PAPER;
            if (st == 0x0304) return SC6012U_ERR_COVER_OPEN;
        }
    }
    return rc;
}

// Continuous-mode per-sheet buffer release CDB (SEND 0x2A, dataType=0x80, qualifier=0x00A2, len=2)
// Reverse-engineered from ScanAPI_x64.dll @ 0x180016490..0x180016535
void sc6012u_build_release_page_cdb(uint8_t out_cdb[12]) {
    if (!out_cdb) return;
    memset(out_cdb, 0, 12);
    out_cdb[0] = 0x2A; // SEND
    out_cdb[2] = 0x80; // Data type: vendor control
    out_cdb[4] = 0xA2; // Qualifier: release/pop completed sheet from internal RAM buffer
    out_cdb[8] = 0x02; // Transfer length: 2 bytes (00 00)
}

int sc6012u_release_page(sc6012u_handle_t *h) {
    if (!h) return SC6012U_ERR_PARAM;
    uint8_t cdb[12];
    sc6012u_build_release_page_cdb(cdb);
    uint8_t payload[2] = { 0x00, 0x00 };
    uint32_t len = sizeof(payload);
    drv_log(h, "[RELEASE PAGE] SEND 0x2A/0xA2 payload=00 00");
    int rc = sc6012u_scsi_cmd(h, cdb, false, payload, &len);
    if (rc == SC6012U_ERR_CHECK_COND) {
        // ScanAPI_x64.dll @ 0x180016518: CHECK CONDITION on 0x2A/0xA2 signals normal end of ADF stack.
        // Query device status to distinguish real jam/cover-open from normal end-of-batch.
        uint16_t st = 0;
        if (sc6012u_read_device_status(h, &st) == SC6012U_OK) {
            if (st == 0x0307) return SC6012U_ERR_PAPER_JAM;
            if (st == 0x0304) return SC6012U_ERR_COVER_OPEN;
        }
        drv_log(h, "[RELEASE PAGE] 最后一页已释放，连续进纸队列结束");
        return SC6012U_ERR_NO_PAPER;
    }
    return rc;
}

// OBJECT POSITION (0x31) matching ScanAPI_x64.dll @ 0x180015190..0x18001525d
int sc6012u_object_position(sc6012u_handle_t *h, uint8_t action) {
    if (!h) return SC6012U_ERR_PARAM;
    uint8_t cdb[12];
    memset(cdb, 0, sizeof(cdb));
    cdb[0] = 0x31; // OBJECT POSITION
    cdb[1] = action & 0x07;
    uint32_t len = 0;
    return sc6012u_scsi_cmd(h, cdb, false, NULL, &len);
}

int sc6012u_eject_paper(sc6012u_handle_t *h) {
    return sc6012u_object_position(h, 0x01);
}
