#include <ctype.h>
#include <errno.h>
#include <libusb.h>
#include <math.h>
#include <pwd.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

#define MAX_WIDTH 1920
#define MAX_HEIGHT 1080
#define MAX_OUT_FRAME_BYTES (MAX_WIDTH * MAX_HEIGHT)
#define MAX_RAW_FRAME_BYTES (MAX_WIDTH * MAX_HEIGHT * 2)
#define IR_NUM_XFERS 8
#define IR_PKTS_PER_XFER 64
#define MAX_STREAMS 32

typedef enum {
    PIX_UNKNOWN = 0,
    PIX_L8 = 1,     // 8-bit grayscale / L8 / Y800 / GREY (1 byte/px)
    PIX_YUY2 = 2,   // YUY2 / YUYV 4:2:2 (Y in even bytes, 2 bytes/px)
    PIX_NV12 = 3,   // NV12 4:2:0 (Y plane in first W*H bytes, 1.5 bytes/px)
    PIX_Y16 = 4,    // 16-bit IR (upper 8 bits, 2 bytes/px)
    PIX_MJPEG = 5,  // Motion-JPEG (non-raw RGB/webcam)
} IrPixFmt;

typedef struct __attribute__((packed)) {
    char magic[4];      // "IRF1"
    uint16_t width;     // frame width
    uint16_t height;    // frame height
    uint8_t fid;        // UVC FID bit (0 or 1)
    uint8_t is_lit;     // 1 if brighter phase or unstrobed
    uint16_t reserved;  // 0
    float mean_luma;    // 0.0 .. 255.0
} IrFrameHeader;

typedef struct {
    uint16_t vid;
    uint16_t pid;
    uint8_t bus;
    uint8_t addr;
    char port_path[64];
    char manufacturer[128];
    char product[128];

    int vc_iface;
    int vs_iface;
    uint8_t vs_ep;
    int best_alt;
    int best_pkt_size;

    uint8_t format_index;
    uint8_t frame_index;
    uint32_t frame_interval;
    uint16_t width;
    uint16_t height;
    double fps;
    uint8_t bpp;

    IrPixFmt pix_fmt;
    char format_name[16];
    char format_guid[48];
    char xu_guids[4][48];
    int xu_count;
    int ir_xu_unit;
    int ir_xu_cs;

    int openable;
    int claimable;
    int claim_err;
    int is_likely_ir;
    int score;
    char status_label[32];
    char reason[192];
} UvcStreamCandidate;

typedef struct {
    uint16_t vid;
    uint16_t pid;
    int vc_iface;
    int vs_iface;
    uint8_t vs_ep;
    int ir_xu_unit;
    int ir_xu_cs;
    int valid;
} SavedDevicePref;

static volatile sig_atomic_t g_stop = 0;

static void on_signal(int sig) {
    (void)sig;
    g_stop = 1;
}

static uint16_t read_le16(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static uint32_t read_le32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void format_uuid(const uint8_t g[16], char *out, size_t out_sz) {
    snprintf(
        out, out_sz,
        "%08x-%04x-%04x-%02x%02x-%02x%02x%02x%02x%02x%02x",
        read_le32(g),
        read_le16(g + 4),
        read_le16(g + 6),
        g[8], g[9],
        g[10], g[11], g[12], g[13], g[14], g[15]
    );
}

static int is_ms_ir_xu_guid(const uint8_t g[16]) {
    // {0f3f95dc-2632-4c4e-92c9-a04782f43bc8}
    static const uint8_t ms_ir_xu[16] = {
        0xdc, 0x95, 0x3f, 0x0f,
        0x32, 0x26, 0x4e, 0x4c,
        0x92, 0xc9, 0xa0, 0x47, 0x82, 0xf4, 0x3b, 0xc8
    };
    return memcmp(g, ms_ir_xu, 16) == 0;
}

static IrPixFmt classify_format_guid(const uint8_t g[16], char *name_out, size_t name_sz) {
    static const uint8_t mediatype_tail[10] = {0x10, 0x00, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71};
    uint32_t d1 = read_le32(g);
    uint16_t d2 = read_le16(g + 4);
    uint16_t d3 = read_le16(g + 6);

    if (memcmp(g + 6, mediatype_tail, 10) == 0) {
        // KSDATAFORMAT_SUBTYPE_L8 or Microsoft Windows Hello L8 IR ({00000032-0002-...} / 32 00 00 00)
        if ((d1 == 0x00000032u || d1 == 0x32000000u) && (d2 == 0x0000u || d2 == 0x0002u)) {
            snprintf(name_out, name_sz, "L8");
            return PIX_L8;
        }
        if (g[0] == 'Y' && g[1] == '8' && (g[2] == '0' || g[2] == ' ') && (g[3] == '0' || g[3] == ' ')) {
            snprintf(name_out, name_sz, "Y800");
            return PIX_L8;
        }
        if (g[0] == 'G' && g[1] == 'R' && g[2] == 'E' && g[3] == 'Y') {
            snprintf(name_out, name_sz, "GREY");
            return PIX_L8;
        }
        if (g[0] == 'L' && g[1] == '8' && g[2] == ' ' && g[3] == ' ') {
            snprintf(name_out, name_sz, "L8");
            return PIX_L8;
        }
        if (g[0] == 'Y' && g[1] == '1' && g[2] == '6' && g[3] == ' ') {
            snprintf(name_out, name_sz, "Y16");
            return PIX_Y16;
        }
        if (g[0] == 'N' && g[1] == 'V' && g[2] == '1' && g[3] == '2') {
            snprintf(name_out, name_sz, "NV12");
            return PIX_NV12;
        }
        if (g[0] == 'Y' && g[1] == 'U' && g[2] == 'Y' && (g[3] == '2' || g[3] == 'V')) {
            snprintf(name_out, name_sz, "YUY2");
            return PIX_YUY2;
        }
        if (g[0] == 'M' && g[1] == 'J' && g[2] == 'P' && g[3] == 'G') {
            snprintf(name_out, name_sz, "MJPG");
            return PIX_MJPEG;
        }
    }

    // Fallback check when bytes are printable ASCII FourCC
    if (d3 == 0x0010 && memcmp(g + 8, mediatype_tail + 2, 8) == 0 &&
        isalnum((unsigned char)g[0]) && isalnum((unsigned char)g[1])) {
        snprintf(name_out, name_sz, "%c%c%c%c", g[0], g[1], isprint(g[2]) ? g[2] : ' ', isprint(g[3]) ? g[3] : ' ');
        return PIX_UNKNOWN;
    }

    snprintf(name_out, name_sz, "GUID");
    return PIX_UNKNOWN;
}

static void json_escape(const char *src, char *dst, size_t dst_sz) {
    size_t j = 0;
    for (size_t i = 0; src && src[i] && j + 7 < dst_sz; i++) {
        unsigned char c = (unsigned char)src[i];
        if (c == '"' || c == '\\') {
            dst[j++] = '\\';
            dst[j++] = (char)c;
        } else if (c == '\n') {
            dst[j++] = '\\';
            dst[j++] = 'n';
        } else if (c == '\r') {
            dst[j++] = '\\';
            dst[j++] = 'r';
        } else if (c < 0x20) {
            snprintf(dst + j, dst_sz - j, "\\u%04x", c);
            j += 6;
        } else {
            dst[j++] = (char)c;
        }
    }
    dst[j] = '\0';
}

static void resolve_ir_config_path(char *out, size_t out_sz) {
    const char *env_cfg = getenv("GLANCE_IR_CONFIG");
    if (env_cfg && env_cfg[0]) {
        snprintf(out, out_sz, "%s", env_cfg);
        return;
    }
    const char *home = getenv("HOME");
    if (!home || !home[0] || strcmp(home, "/var/root") == 0) {
        const char *sudo_user = getenv("SUDO_USER");
        const char *target_user = (sudo_user && sudo_user[0]) ? sudo_user : getenv("USER");
        struct passwd *pw = target_user ? getpwnam(target_user) : getpwuid(getuid());
        if (pw && pw->pw_dir) home = pw->pw_dir;
    }
    if (!home || !home[0]) home = "/tmp";
    snprintf(out, out_sz, "%s/.macfaceid/ir_device.json", home);
}

static int parse_json_int_field(const char *json, const char *key, int *out_val) {
    char pat[64];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *p = strstr(json, pat);
    if (!p) return 0;
    p = strchr(p + strlen(pat), ':');
    if (!p) return 0;
    p++;
    while (*p && isspace((unsigned char)*p)) p++;
    if (!isdigit((unsigned char)*p) && *p != '-') return 0;
    *out_val = (int)strtol(p, NULL, 0);
    return 1;
}

static void load_saved_pref(SavedDevicePref *pref) {
    memset(pref, 0, sizeof(*pref));
    pref->vc_iface = -1;
    pref->vs_iface = -1;
    pref->ir_xu_unit = -1;
    pref->ir_xu_cs = 9;

    char path[1024];
    resolve_ir_config_path(path, sizeof(path));
    FILE *f = fopen(path, "r");
    if (f) {
        char buf[2048];
        size_t n = fread(buf, 1, sizeof(buf) - 1, f);
        fclose(f);
        buf[n] = '\0';
        int v = 0;
        if (parse_json_int_field(buf, "vid", &v)) pref->vid = (uint16_t)v;
        if (parse_json_int_field(buf, "pid", &v)) pref->pid = (uint16_t)v;
        if (parse_json_int_field(buf, "vc_iface", &v)) pref->vc_iface = v;
        if (parse_json_int_field(buf, "vs_iface", &v)) pref->vs_iface = v;
        if (parse_json_int_field(buf, "vs_ep", &v)) pref->vs_ep = (uint8_t)v;
        if (parse_json_int_field(buf, "ir_xu_unit", &v)) pref->ir_xu_unit = v;
        if (parse_json_int_field(buf, "ir_xu_cs", &v)) pref->ir_xu_cs = v;
        if (pref->vid != 0 && pref->pid != 0 && pref->vs_iface >= 0) {
            pref->valid = 1;
        }
    }

    const char *env_vid = getenv("GLANCE_IR_VID");
    const char *env_pid = getenv("GLANCE_IR_PID");
    const char *env_vc = getenv("GLANCE_IR_VC");
    const char *env_vs = getenv("GLANCE_IR_VS");
    const char *env_ep = getenv("GLANCE_IR_EP");
    const char *env_xu = getenv("GLANCE_IR_XU");
    const char *env_cs = getenv("GLANCE_IR_XU_CS");
    if (env_vid && env_pid) {
        pref->vid = (uint16_t)strtol(env_vid, NULL, 0);
        pref->pid = (uint16_t)strtol(env_pid, NULL, 0);
        pref->valid = 1;
    }
    if (env_vc) pref->vc_iface = (int)strtol(env_vc, NULL, 0);
    if (env_vs) pref->vs_iface = (int)strtol(env_vs, NULL, 0);
    if (env_ep) pref->vs_ep = (uint8_t)strtol(env_ep, NULL, 0);
    if (env_xu) pref->ir_xu_unit = (int)strtol(env_xu, NULL, 0);
    if (env_cs) pref->ir_xu_cs = (int)strtol(env_cs, NULL, 0);
}

static int save_ir_config(const UvcStreamCandidate *c) {
    char path[1024];
    resolve_ir_config_path(path, sizeof(path));

    // Ensure parent ~/.macfaceid directory exists
    char dir[1024];
    snprintf(dir, sizeof(dir), "%s", path);
    char *slash = strrchr(dir, '/');
    if (slash) {
        *slash = '\0';
        mkdir(dir, 0755);
    }

    FILE *f = fopen(path, "w");
    if (!f) return -1;
    char esc_prod[256];
    json_escape(c->product, esc_prod, sizeof(esc_prod));
    fprintf(
        f,
        "{\n"
        "  \"vid\": %u,\n"
        "  \"pid\": %u,\n"
        "  \"vid_hex\": \"0x%04X\",\n"
        "  \"pid_hex\": \"0x%04X\",\n"
        "  \"product\": \"%s\",\n"
        "  \"vc_iface\": %d,\n"
        "  \"vs_iface\": %d,\n"
        "  \"vs_ep\": %u,\n"
        "  \"ep_hex\": \"0x%02X\",\n"
        "  \"format_index\": %u,\n"
        "  \"frame_index\": %u,\n"
        "  \"width\": %u,\n"
        "  \"height\": %u,\n"
        "  \"pix_fmt\": \"%s\",\n"
        "  \"ir_xu_unit\": %d,\n"
        "  \"ir_xu_cs\": %d\n"
        "}\n",
        c->vid, c->pid, c->vid, c->pid, esc_prod,
        c->vc_iface, c->vs_iface, c->vs_ep, c->vs_ep,
        c->format_index, c->frame_index,
        c->width, c->height, c->format_name,
        c->ir_xu_unit, c->ir_xu_cs
    );
    fclose(f);
    return 0;
}

typedef struct {
    int vc_iface;
    int linked_vs[8];
    int linked_count;
    int ir_xu_unit;
    int has_ms_ir_xu;
    char xu_guids[4][48];
    int xu_count;
} VcGroup;

static void parse_vc_descriptors(const uint8_t *buf, int len, int vc_iface, VcGroup *vc) {
    vc->vc_iface = vc_iface;
    vc->linked_count = 0;
    vc->ir_xu_unit = -1;
    vc->has_ms_ir_xu = 0;
    vc->xu_count = 0;

    int off = 0;
    while (off + 3 <= len) {
        uint8_t dlen = buf[off];
        if (dlen < 3 || off + dlen > len) break;
        uint8_t dtype = buf[off + 1];
        uint8_t sub = buf[off + 2];
        if (dtype == 0x24) {
            if (sub == 0x01 && dlen >= 12) { // VC_HEADER
                uint8_t n = buf[off + 11];
                for (int k = 0; k < n && off + 12 + k < off + dlen && vc->linked_count < 8; k++) {
                    vc->linked_vs[vc->linked_count++] = buf[off + 12 + k];
                }
            } else if (sub == 0x06 && dlen >= 24) { // VC_EXTENSION_UNIT
                uint8_t unit_id = buf[off + 3];
                const uint8_t *guid = buf + off + 4;
                if (is_ms_ir_xu_guid(guid)) {
                    vc->has_ms_ir_xu = 1;
                    vc->ir_xu_unit = unit_id;
                }
                if (vc->xu_count < 4) {
                    format_uuid(guid, vc->xu_guids[vc->xu_count++], 48);
                }
            }
        }
        off += dlen;
    }
}

typedef struct {
    int found;
    IrPixFmt pix_fmt;
    char format_name[16];
    char format_guid[48];
    uint8_t format_index;
    uint8_t frame_index;
    uint32_t frame_interval;
    uint16_t width;
    uint16_t height;
    uint8_t bpp;
    double fps;
    int score;
} VsFormatPick;

static int score_format_frame(IrPixFmt pf, uint16_t w, uint16_t h, double fps) {
    if (w == 0 || h == 0 || w > MAX_WIDTH || h > MAX_HEIGHT) return -1000;
    int s = 0;
    if (pf == PIX_L8) s += 500;
    else if (pf == PIX_Y16) s += 420;
    else if (pf == PIX_NV12) s += 160;
    else if (pf == PIX_YUY2) s += 120;
    else if (pf == PIX_MJPEG) s += 40;
    else return -500;

    // Prefer typical Windows Hello IR dimensions (340..640 wide)
    if (w == 640 && h == 360) s += 60;
    else if (w == 400 && h == 400) s += 55;
    else if (w == 480 && h == 480) s += 55;
    else if (w == 640 && h == 480) s += 50;
    else if (w == 340 && h == 340) s += 48;
    else if (w >= 300 && w <= 720 && h >= 240 && h <= 720) s += 40;
    else if (w >= 200 && w <= 1280) s += 20;

    if (fps >= 14.0 && fps <= 35.0) s += 15;
    else if (fps >= 7.0) s += 5;
    return s;
}

static void scan_vs_formats(const uint8_t *buf, int len, VsFormatPick *best, uint8_t *vs_input_ep) {
    IrPixFmt cur_pf = PIX_UNKNOWN;
    char cur_fname[16] = "UNKNOWN";
    char cur_fguid[48] = "";
    uint8_t cur_fmt_idx = 0;
    uint8_t cur_bpp = 8;

    int off = 0;
    while (off + 3 <= len) {
        uint8_t dlen = buf[off];
        if (dlen < 3 || off + dlen > len) break;
        uint8_t dtype = buf[off + 1];
        uint8_t sub = buf[off + 2];

        if (dtype == 0x24) {
            if (sub == 0x01 && dlen >= 13 && vs_input_ep) { // VS_INPUT_HEADER
                if (*vs_input_ep == 0 && (buf[off + 6] & 0x80)) {
                    *vs_input_ep = buf[off + 6];
                }
            } else if ((sub == 0x04 || sub == 0x10) && dlen >= 27) {
                // VS_FORMAT_UNCOMPRESSED (0x04) or VS_FORMAT_FRAME_BASED (0x10)
                cur_fmt_idx = buf[off + 3];
                cur_pf = classify_format_guid(buf + off + 5, cur_fname, sizeof(cur_fname));
                format_uuid(buf + off + 5, cur_fguid, sizeof(cur_fguid));
                cur_bpp = buf[off + 21];
            } else if ((sub == 0x06 || sub == 0x07) && dlen >= 11) {
                // VS_FORMAT_MJPEG (0x06) / VS_FRAME_MJPEG (0x07)
                if (sub == 0x06) {
                    cur_fmt_idx = buf[off + 3];
                    cur_pf = PIX_MJPEG;
                    snprintf(cur_fname, sizeof(cur_fname), "MJPEG");
                    snprintf(cur_fguid, sizeof(cur_fguid), "MJPEG");
                    cur_bpp = 16;
                } else {
                    uint8_t fidx = buf[off + 3];
                    uint16_t w = read_le16(buf + off + 5);
                    uint16_t h = read_le16(buf + off + 7);
                    uint32_t interval = (dlen >= 25) ? read_le32(buf + off + 21) : 333333;
                    double fps = interval > 0 ? 10000000.0 / (double)interval : 30.0;
                    int sc = score_format_frame(cur_pf, w, h, fps);
                    if (sc > best->score || !best->found) {
                        best->found = 1;
                        best->pix_fmt = cur_pf;
                        snprintf(best->format_name, sizeof(best->format_name), "%s", cur_fname);
                        snprintf(best->format_guid, sizeof(best->format_guid), "%s", cur_fguid);
                        best->format_index = cur_fmt_idx;
                        best->frame_index = fidx;
                        best->frame_interval = interval;
                        best->width = w;
                        best->height = h;
                        best->bpp = cur_bpp;
                        best->fps = fps;
                        best->score = sc;
                    }
                }
            } else if ((sub == 0x05 || sub == 0x11) && dlen >= 25 && cur_fmt_idx > 0) {
                // VS_FRAME_UNCOMPRESSED (0x05) or VS_FRAME_FRAME_BASED (0x11)
                uint8_t fidx = buf[off + 3];
                uint16_t w = read_le16(buf + off + 5);
                uint16_t h = read_le16(buf + off + 7);
                uint32_t interval = read_le32(buf + off + 21);
                if (interval == 0 && dlen >= 26) interval = 666666;
                double fps = interval > 0 ? 10000000.0 / (double)interval : 15.0;
                int sc = score_format_frame(cur_pf, w, h, fps);
                if (sc > best->score || !best->found) {
                    best->found = 1;
                    best->pix_fmt = cur_pf;
                    snprintf(best->format_name, sizeof(best->format_name), "%s", cur_fname);
                    snprintf(best->format_guid, sizeof(best->format_guid), "%s", cur_fguid);
                    best->format_index = cur_fmt_idx;
                    best->frame_index = fidx;
                    best->frame_interval = interval;
                    best->width = w;
                    best->height = h;
                    best->bpp = cur_bpp;
                    best->fps = fps;
                    best->score = sc;
                }
            }
        }
        off += dlen;
    }
}

static int find_alt_for_payload(
    const struct libusb_config_descriptor *cfg,
    int vs_iface,
    uint8_t vs_ep,
    uint32_t target_payload,
    int *out_alt,
    int *out_pkt
) {
    int chosen_alt = -1;
    int chosen_pkt = 0x7fffffff;
    int fallback_alt = -1;
    int fallback_pkt = 0;

    for (int i = 0; i < cfg->bNumInterfaces; i++) {
        const struct libusb_interface *ifc = &cfg->interface[i];
        for (int a = 0; a < ifc->num_altsetting; a++) {
            const struct libusb_interface_descriptor *d = &ifc->altsetting[a];
            if (d->bInterfaceNumber != vs_iface || d->bNumEndpoints == 0) continue;
            uint8_t ep_addr = d->endpoint[0].bEndpointAddress;
            if (vs_ep != 0 && ep_addr != vs_ep) continue;
            if ((ep_addr & 0x80) == 0) continue;
            if ((d->endpoint[0].bmAttributes & 0x03) != LIBUSB_TRANSFER_TYPE_ISOCHRONOUS &&
                (d->endpoint[0].bmAttributes & 0x03) != LIBUSB_TRANSFER_TYPE_BULK) {
                continue;
            }
            uint16_t raw_max = d->endpoint[0].wMaxPacketSize;
            int mult = ((raw_max >> 11) & 0x03) + 1;
            int pkt_bytes = mult * (raw_max & 0x07FF);
            if (pkt_bytes > fallback_pkt) {
                fallback_pkt = pkt_bytes;
                fallback_alt = d->bAlternateSetting;
            }
            if ((uint32_t)pkt_bytes >= target_payload && pkt_bytes < chosen_pkt) {
                chosen_alt = d->bAlternateSetting;
                chosen_pkt = pkt_bytes;
            }
        }
    }

    if (chosen_alt > 0) {
        *out_alt = chosen_alt;
        *out_pkt = chosen_pkt;
        return 1;
    }
    if (fallback_alt > 0) {
        *out_alt = fallback_alt;
        *out_pkt = fallback_pkt;
        return 1;
    }
    return 0;
}

static int compare_candidates(const void *pa, const void *pb) {
    const UvcStreamCandidate *a = (const UvcStreamCandidate *)pa;
    const UvcStreamCandidate *b = (const UvcStreamCandidate *)pb;
    if (b->score != a->score) return b->score - a->score;
    return a->vs_iface - b->vs_iface;
}

static int discover_uvc_candidates(
    libusb_context *ctx,
    UvcStreamCandidate *out,
    int max_out,
    int test_claim
) {
    libusb_device **list = NULL;
    ssize_t cnt = libusb_get_device_list(ctx, &list);
    if (cnt < 0) return 0;

    int found = 0;
    for (ssize_t idx = 0; idx < cnt && found < max_out; idx++) {
        libusb_device *dev = list[idx];
        struct libusb_device_descriptor dd;
        if (libusb_get_device_descriptor(dev, &dd) != 0) continue;

        struct libusb_config_descriptor *cfg = NULL;
        if (libusb_get_active_config_descriptor(dev, &cfg) != 0 || !cfg) continue;

        // First collect all VideoControl (0x0E / 0x01) interfaces on this device
        VcGroup vc_groups[8];
        int vc_count = 0;
        int has_uvc_vs = 0;

        for (int i = 0; i < cfg->bNumInterfaces; i++) {
            const struct libusb_interface *ifc = &cfg->interface[i];
            for (int a = 0; a < ifc->num_altsetting; a++) {
                const struct libusb_interface_descriptor *d = &ifc->altsetting[a];
                if (d->bInterfaceClass == LIBUSB_CLASS_VIDEO && d->bInterfaceSubClass == 1) {
                    if (vc_count < 8 && d->extra && d->extra_length > 0) {
                        parse_vc_descriptors(d->extra, d->extra_length, d->bInterfaceNumber, &vc_groups[vc_count]);
                        vc_count++;
                    } else if (vc_count < 8 && a == 0) {
                        memset(&vc_groups[vc_count], 0, sizeof(VcGroup));
                        vc_groups[vc_count].vc_iface = d->bInterfaceNumber;
                        vc_groups[vc_count].ir_xu_unit = -1;
                        vc_count++;
                    }
                } else if (d->bInterfaceClass == LIBUSB_CLASS_VIDEO && d->bInterfaceSubClass == 2) {
                    has_uvc_vs = 1;
                }
            }
        }

        if (!has_uvc_vs) {
            libusb_free_config_descriptor(cfg);
            continue;
        }

        uint8_t bus = libusb_get_bus_number(dev);
        uint8_t addr = libusb_get_device_address(dev);
        uint8_t ports[8];
        int nports = libusb_get_port_numbers(dev, ports, sizeof(ports));
        char port_str[64] = "";
        if (nports > 0) {
            size_t off = 0;
            off += (size_t)snprintf(port_str + off, sizeof(port_str) - off, "%u:", bus);
            for (int p = 0; p < nports && off + 8 < sizeof(port_str); p++) {
                off += (size_t)snprintf(port_str + off, sizeof(port_str) - off, "%s%u", p ? "." : "", ports[p]);
            }
        } else {
            snprintf(port_str, sizeof(port_str), "%u-%u", bus, addr);
        }

        char mfg[128] = "";
        char prod[128] = "";
        libusb_device_handle *h = NULL;
        int openable = 0;
        if (libusb_open(dev, &h) == 0 && h) {
            openable = 1;
            if (dd.iManufacturer) {
                libusb_get_string_descriptor_ascii(h, dd.iManufacturer, (unsigned char *)mfg, sizeof(mfg) - 1);
            }
            if (dd.iProduct) {
                libusb_get_string_descriptor_ascii(h, dd.iProduct, (unsigned char *)prod, sizeof(prod) - 1);
            }
        }
        if (!prod[0]) {
            snprintf(prod, sizeof(prod), "USB Camera (%04X:%04X)", dd.idVendor, dd.idProduct);
        }

        // Inspect each VideoStreaming interface
        for (int i = 0; i < cfg->bNumInterfaces && found < max_out; i++) {
            const struct libusb_interface *ifc = &cfg->interface[i];
            const struct libusb_interface_descriptor *d0 = ifc->num_altsetting > 0 ? &ifc->altsetting[0] : NULL;
            if (!d0 || d0->bInterfaceClass != LIBUSB_CLASS_VIDEO || d0->bInterfaceSubClass != 2) continue;

            int vs_iface = d0->bInterfaceNumber;
            VsFormatPick fmt;
            memset(&fmt, 0, sizeof(fmt));
            uint8_t vs_ep = 0;

            for (int a = 0; a < ifc->num_altsetting; a++) {
                const struct libusb_interface_descriptor *da = &ifc->altsetting[a];
                if (da->extra && da->extra_length > 0) {
                    scan_vs_formats(da->extra, da->extra_length, &fmt, &vs_ep);
                }
                if (vs_ep == 0 && da->bNumEndpoints > 0 && (da->endpoint[0].bEndpointAddress & 0x80)) {
                    vs_ep = da->endpoint[0].bEndpointAddress;
                }
            }
            if (cfg->extra && cfg->extra_length > 0 && !fmt.found) {
                scan_vs_formats(cfg->extra, cfg->extra_length, &fmt, &vs_ep);
            }

            // Match owning VideoControl interface
            const VcGroup *owner_vc = NULL;
            for (int k = 0; k < vc_count; k++) {
                for (int j = 0; j < vc_groups[k].linked_count; j++) {
                    if (vc_groups[k].linked_vs[j] == vs_iface) {
                        owner_vc = &vc_groups[k];
                        break;
                    }
                }
                if (owner_vc) break;
            }
            if (!owner_vc && vc_count > 0) {
                // Standard pairing: VC is usually vs_iface - 1
                for (int k = 0; k < vc_count; k++) {
                    if (vc_groups[k].vc_iface == vs_iface - 1) {
                        owner_vc = &vc_groups[k];
                        break;
                    }
                }
                if (!owner_vc) owner_vc = &vc_groups[vc_count - 1];
            }

            int best_alt = -1;
            int best_pkt = 0;
            find_alt_for_payload(cfg, vs_iface, vs_ep, 1024, &best_alt, &best_pkt);

            UvcStreamCandidate c;
            memset(&c, 0, sizeof(c));
            c.vid = dd.idVendor;
            c.pid = dd.idProduct;
            c.bus = bus;
            c.addr = addr;
            snprintf(c.port_path, sizeof(c.port_path), "%s", port_str);
            snprintf(c.manufacturer, sizeof(c.manufacturer), "%s", mfg);
            snprintf(c.product, sizeof(c.product), "%s", prod);
            c.vc_iface = owner_vc ? owner_vc->vc_iface : (vs_iface > 0 ? vs_iface - 1 : 0);
            c.vs_iface = vs_iface;
            c.vs_ep = vs_ep;
            c.best_alt = best_alt;
            c.best_pkt_size = best_pkt;
            c.format_index = fmt.found ? fmt.format_index : 1;
            c.frame_index = fmt.found ? fmt.frame_index : 1;
            c.frame_interval = fmt.found ? fmt.frame_interval : 666666;
            c.width = fmt.found ? fmt.width : 640;
            c.height = fmt.found ? fmt.height : 360;
            c.fps = fmt.found ? fmt.fps : 15.0;
            c.bpp = fmt.found ? fmt.bpp : 8;
            c.pix_fmt = fmt.pix_fmt;
            snprintf(c.format_name, sizeof(c.format_name), "%s", fmt.found ? fmt.format_name : "UNKNOWN");
            snprintf(c.format_guid, sizeof(c.format_guid), "%s", fmt.found ? fmt.format_guid : "");

            if (owner_vc) {
                c.ir_xu_unit = owner_vc->ir_xu_unit;
                c.ir_xu_cs = owner_vc->has_ms_ir_xu ? 9 : 0;
                c.xu_count = owner_vc->xu_count;
                for (int x = 0; x < owner_vc->xu_count; x++) {
                    snprintf(c.xu_guids[x], 48, "%s", owner_vc->xu_guids[x]);
                }
            } else {
                c.ir_xu_unit = -1;
                c.ir_xu_cs = 0;
            }

            c.openable = openable;
            c.claimable = 0;
            c.claim_err = 0;
            if (test_claim && h) {
                int cr = libusb_claim_interface(h, vs_iface);
                c.claim_err = cr;
                if (cr == 0) {
                    c.claimable = 1;
                    libusb_release_interface(h, vs_iface);
                }
            }

            int true_ir_fmt = (c.pix_fmt == PIX_L8 || c.pix_fmt == PIX_Y16);
            int has_ms_xu = (owner_vc && owner_vc->has_ms_ir_xu);
            int is_secondary_uvc = (vs_iface >= 2 || vc_count >= 2);
            int usable_raw_fmt = (true_ir_fmt || c.pix_fmt == PIX_NV12 || c.pix_fmt == PIX_YUY2);

            c.is_likely_ir = 0;
            if (true_ir_fmt) {
                c.is_likely_ir = 1;
            } else if (has_ms_xu && usable_raw_fmt) {
                c.is_likely_ir = 1;
            } else if (is_secondary_uvc && usable_raw_fmt && c.claimable && (vc_count >= 2 || vs_iface >= 3)) {
                c.is_likely_ir = 1;
            }

            int total_score = 0;
            if (c.is_likely_ir) {
                total_score += true_ir_fmt ? 300 : 120;
                if (has_ms_xu) total_score += 80;
                if (is_secondary_uvc) total_score += 40;
                if (c.claimable || !test_claim) total_score += 200;
                if (best_alt > 0 && vs_ep != 0) total_score += 40;
                total_score += (fmt.score > 0 ? fmt.score : 0);
            } else {
                total_score = (fmt.score / 10);
            }
            c.score = total_score;

            if (c.is_likely_ir) {
                if (!c.openable) {
                    snprintf(c.status_label, sizeof(c.status_label), "LOCKED");
                    snprintf(c.reason, sizeof(c.reason), "IR descriptor found, but USB device could not be opened");
                } else if (!test_claim) {
                    snprintf(c.status_label, sizeof(c.status_label), "IR_READY");
                    snprintf(c.reason, sizeof(c.reason), "Windows Hello IR UVC stream detected (%s %ux%u)", c.format_name, c.width, c.height);
                } else if (c.claimable) {
                    snprintf(c.status_label, sizeof(c.status_label), "IR_READY");
                    snprintf(c.reason, sizeof(c.reason), "Unclaimed by macOS UVCAssistant; ready for user-space USB IR");
                } else {
                    snprintf(c.status_label, sizeof(c.status_label), "IR_BUSY");
                    snprintf(c.reason, sizeof(c.reason), "IR stream detected, but interface IF#%d is currently claimed/busy (%s)", vs_iface, libusb_error_name(c.claim_err));
                }
            } else {
                snprintf(c.status_label, sizeof(c.status_label), "RGB_WEBCAM");
                if (test_claim && !c.claimable) {
                    snprintf(c.reason, sizeof(c.reason), "Standard RGB webcam managed by macOS AVFoundation (%s %ux%u)", c.format_name, c.width, c.height);
                } else {
                    snprintf(c.reason, sizeof(c.reason), "Standard webcam stream (%s %ux%u)", c.format_name, c.width, c.height);
                }
            }

            out[found++] = c;
        }

        if (h) libusb_close(h);
        libusb_free_config_descriptor(cfg);
    }

    libusb_free_device_list(list, 1);
    if (found > 1) {
        qsort(out, (size_t)found, sizeof(UvcStreamCandidate), compare_candidates);
    }
    return found;
}

static const UvcStreamCandidate *pick_target_candidate(
    const UvcStreamCandidate *cands,
    int count,
    const SavedDevicePref *pref,
    int require_claimable
) {
    if (pref && pref->valid) {
        for (int i = 0; i < count; i++) {
            const UvcStreamCandidate *c = &cands[i];
            if (c->vid == pref->vid && c->pid == pref->pid &&
                (pref->vs_iface < 0 || c->vs_iface == pref->vs_iface) &&
                c->is_likely_ir && (!require_claimable || c->claimable)) {
                return c;
            }
        }
    }
    for (int i = 0; i < count; i++) {
        if (cands[i].is_likely_ir && cands[i].openable && (!require_claimable || cands[i].claimable)) {
            return &cands[i];
        }
    }
    return NULL;
}

static void print_scan_human(const UvcStreamCandidate *cands, int count, const UvcStreamCandidate *best, const char *saved_path) {
    printf("Glance USB IR Sensor Checker\n");
    printf("============================\n");
    if (count == 0) {
        printf("No USB Video Class (UVC) cameras detected on any USB bus.\n");
        printf("Tip: On a Hackintosh laptop, verify USB port mapping includes the internal HS port for your camera.\n");
        return;
    }
    for (int i = 0; i < count; i++) {
        const UvcStreamCandidate *c = &cands[i];
        printf(
            "[%d] %s (VID:PID %04X:%04X, port %s)\n"
            "    Status : %s - %s\n"
            "    USB IF : VC IF#%d -> VS IF#%d | EP 0x%02X | Alt #%d (pkt %dB)\n"
            "    Format : %s (%ux%u @ %.1ffps, GUID %s)\n",
            i + 1, c->product, c->vid, c->pid, c->port_path,
            c->status_label, c->reason,
            c->vc_iface, c->vs_iface, c->vs_ep, c->best_alt, c->best_pkt_size,
            c->format_name, c->width, c->height, c->fps,
            c->format_guid[0] ? c->format_guid : "n/a"
        );
        if (c->ir_xu_unit > 0) {
            printf("    IR XU  : Unit #%d (Microsoft IR Extension Unit detected)\n", c->ir_xu_unit);
        }
    }
    printf("\nSummary: ");
    if (best) {
        printf(
            "READY -> %s (%04X:%04X) VC IF#%d / VS IF#%d EP 0x%02X (%s %ux%u)\n",
            best->product, best->vid, best->pid, best->vc_iface, best->vs_iface,
            best->vs_ep, best->format_name, best->width, best->height
        );
        if (saved_path) {
            printf("Saved discovered sensor config to: %s\n", saved_path);
        }
    } else {
        int had_busy_ir = 0;
        for (int i = 0; i < count; i++) {
            if (cands[i].is_likely_ir) had_busy_ir = 1;
        }
        if (had_busy_ir) {
            printf("IR sensor found, but its USB interface is currently busy or claimed.\n");
        } else {
            printf("No unclaimed Windows Hello IR stream detected; Glance will use standard RGB webcam.\n");
        }
    }
}

static void print_scan_json(const UvcStreamCandidate *cands, int count, const UvcStreamCandidate *best) {
    char esc_mfg[256], esc_prod[256], esc_reason[384], esc_port[128];
    printf("{\n");
    if (best) {
        json_escape(best->product, esc_prod, sizeof(esc_prod));
        printf(
            "  \"summary\": \"Found %s (%04X:%04X) • VC IF#%d / VS IF#%d • EP 0x%02X • %s %ux%u\",\n"
            "  \"recommended\": {\n"
            "    \"vid\": %u, \"pid\": %u, \"vidHex\": \"%04X\", \"pidHex\": \"%04X\",\n"
            "    \"product\": \"%s\", \"portPath\": \"%s\",\n"
            "    \"vcIface\": %d, \"vsIface\": %d, \"vsEp\": %u, \"epHex\": \"0x%02X\",\n"
            "    \"width\": %u, \"height\": %u, \"fps\": %.1f,\n"
            "    \"formatName\": \"%s\", \"formatGuid\": \"%s\",\n"
            "    \"irXuUnit\": %d, \"claimable\": %s\n"
            "  },\n",
            esc_prod, best->vid, best->pid, best->vc_iface, best->vs_iface, best->vs_ep,
            best->format_name, best->width, best->height,
            best->vid, best->pid, best->vid, best->pid, esc_prod, best->port_path,
            best->vc_iface, best->vs_iface, best->vs_ep, best->vs_ep,
            best->width, best->height, best->fps, best->format_name, best->format_guid,
            best->ir_xu_unit, best->claimable ? "true" : "false"
        );
    } else {
        int had_busy_ir = 0;
        for (int i = 0; i < count; i++) {
            if (cands[i].is_likely_ir) had_busy_ir = 1;
        }
        printf(
            "  \"summary\": \"%s\",\n"
            "  \"recommended\": null,\n",
            had_busy_ir
                ? "Windows Hello IR interface found, but currently busy or claimed by another process."
                : (count > 0
                    ? "No dedicated Windows Hello IR stream detected on connected USB cameras."
                    : "No USB cameras detected on USB buses.")
        );
    }

    printf("  \"streams\": [\n");
    for (int i = 0; i < count; i++) {
        const UvcStreamCandidate *c = &cands[i];
        json_escape(c->manufacturer, esc_mfg, sizeof(esc_mfg));
        json_escape(c->product, esc_prod, sizeof(esc_prod));
        json_escape(c->reason, esc_reason, sizeof(esc_reason));
        json_escape(c->port_path, esc_port, sizeof(esc_port));
        printf(
            "    {\n"
            "      \"vid\": %u, \"pid\": %u, \"vidHex\": \"%04X\", \"pidHex\": \"%04X\",\n"
            "      \"portPath\": \"%s\", \"manufacturer\": \"%s\", \"product\": \"%s\",\n"
            "      \"vcIface\": %d, \"vsIface\": %d, \"vsEp\": %u, \"epHex\": \"0x%02X\",\n"
            "      \"bestAlt\": %d, \"bestPacketSize\": %d,\n"
            "      \"width\": %u, \"height\": %u, \"fps\": %.1f,\n"
            "      \"formatName\": \"%s\", \"formatGuid\": \"%s\",\n"
            "      \"irXuUnit\": %d, \"hasMicrosoftIrXu\": %s,\n"
            "      \"openable\": %s, \"claimable\": %s, \"isLikelyIR\": %s,\n"
            "      \"score\": %d, \"status\": \"%s\", \"reason\": \"%s\"\n"
            "    }%s\n",
            c->vid, c->pid, c->vid, c->pid,
            esc_port, esc_mfg, esc_prod,
            c->vc_iface, c->vs_iface, c->vs_ep, c->vs_ep,
            c->best_alt, c->best_pkt_size,
            c->width, c->height, c->fps,
            c->format_name, c->format_guid,
            c->ir_xu_unit, c->ir_xu_unit > 0 ? "true" : "false",
            c->openable ? "true" : "false", c->claimable ? "true" : "false", c->is_likely_ir ? "true" : "false",
            c->score, c->status_label, esc_reason,
            (i + 1 < count) ? "," : ""
        );
    }
    printf("  ]\n}\n");
}

static long elapsed_ms(const struct timeval *t0) {
    struct timeval now;
    gettimeofday(&now, NULL);
    return (now.tv_sec - t0->tv_sec) * 1000L + (now.tv_usec - t0->tv_usec) / 1000L;
}

static int write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, p + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return -1;
        off += (size_t)n;
    }
    return 0;
}

typedef struct {
    int emit_all;
    int max_frames;
    int emitted_frames;
    int active_xfers;

    uint16_t width;
    uint16_t height;
    uint32_t out_bytes;
    uint32_t min_raw_bytes;
    IrPixFmt pix_fmt;

    uint8_t *work_buf;
    uint32_t work_cap;
    uint32_t work_pos;
    int cur_fid;

    int have_first_buf;
    uint8_t *first_buf;
    int first_fid;
    float first_mean;

    uint8_t *gray_scratch;

    int have_fid_mean[2];
    float last_fid_mean[2];
    int locked_lit_fid;
} StreamState;

static void convert_to_gray(const StreamState *st, const uint8_t *src, uint8_t *dst) {
    uint32_t n = st->out_bytes;
    if (st->pix_fmt == PIX_YUY2) {
        for (uint32_t i = 0; i < n; i++) {
            dst[i] = src[i * 2];
        }
    } else if (st->pix_fmt == PIX_Y16) {
        for (uint32_t i = 0; i < n; i++) {
            dst[i] = src[i * 2 + 1];
        }
    } else {
        // PIX_L8 or PIX_NV12 (first W*H bytes are Y plane)
        memcpy(dst, src, n);
    }
}

static void emit_frame(StreamState *st, const uint8_t *pixels, uint8_t fid, uint8_t is_lit, float mean_luma) {
    if (g_stop) return;
    if (st->max_frames > 0 && st->emitted_frames >= st->max_frames) return;

    IrFrameHeader hdr;
    memcpy(hdr.magic, "IRF1", 4);
    hdr.width = st->width;
    hdr.height = st->height;
    hdr.fid = fid;
    hdr.is_lit = is_lit;
    hdr.reserved = 0;
    hdr.mean_luma = mean_luma;

    if (write_all(STDOUT_FILENO, &hdr, sizeof(hdr)) != 0 ||
        write_all(STDOUT_FILENO, pixels, st->out_bytes) != 0) {
        g_stop = 1;
        return;
    }
    st->emitted_frames++;
    if (st->max_frames > 0 && st->emitted_frames >= st->max_frames) {
        g_stop = 1;
    }
}

static void handle_complete_frame(StreamState *st, uint8_t fid) {
    convert_to_gray(st, st->work_buf, st->gray_scratch);

    uint64_t sum = 0;
    for (uint32_t i = 0; i < st->out_bytes; i++) {
        sum += st->gray_scratch[i];
    }
    float mean = (float)((double)sum / (double)st->out_bytes);

    if (st->emit_all) {
        emit_frame(st, st->gray_scratch, fid, 1, mean);
        return;
    }

    int idx = fid & 1;
    st->have_fid_mean[idx] = 1;
    st->last_fid_mean[idx] = mean;

    // Wait for an opposite-phase frame only when frame #1 is dim (likely IR-off ambient).
    // When frame #1 already has strong luma (>= 10.0), emit it right away instead of stalling ~70ms.
    if (!st->have_fid_mean[idx ^ 1]) {
        if (mean >= 10.0f) {
            emit_frame(st, st->gray_scratch, (uint8_t)idx, 1, mean);
            return;
        }
        memcpy(st->first_buf, st->gray_scratch, st->out_bytes);
        st->first_fid = idx;
        st->first_mean = mean;
        st->have_first_buf = 1;
        return;
    }

    float other_mean = st->last_fid_mean[idx ^ 1];
    if (st->have_first_buf) {
        int fidx = st->first_fid & 1;
        if (st->first_mean >= mean + 1.5f) {
            st->locked_lit_fid = fidx;
            emit_frame(st, st->first_buf, (uint8_t)fidx, 1, st->first_mean);
            st->have_first_buf = 0;
            return;
        } else if (mean >= st->first_mean + 1.5f) {
            st->locked_lit_fid = idx;
            st->have_first_buf = 0;
            emit_frame(st, st->gray_scratch, (uint8_t)idx, 1, mean);
            return;
        } else {
            emit_frame(st, st->first_buf, (uint8_t)fidx, 1, st->first_mean);
            st->have_first_buf = 0;
            emit_frame(st, st->gray_scratch, (uint8_t)idx, 1, mean);
            return;
        }
    }

    float diff = fabsf(mean - other_mean);
    if (diff >= 1.5f) {
        st->locked_lit_fid = (mean >= other_mean) ? idx : (idx ^ 1);
        if (idx == st->locked_lit_fid) {
            emit_frame(st, st->gray_scratch, (uint8_t)idx, 1, mean);
        }
    } else {
        emit_frame(st, st->gray_scratch, (uint8_t)idx, 1, mean);
    }
}

static void LIBUSB_CALL iso_callback(struct libusb_transfer *xfer) {
    StreamState *st = (StreamState *)xfer->user_data;
    if (xfer->status == LIBUSB_TRANSFER_CANCELLED || g_stop) {
        st->active_xfers--;
        return;
    }

    for (int i = 0; i < xfer->num_iso_packets; i++) {
        struct libusb_iso_packet_descriptor *p = &xfer->iso_packet_desc[i];
        if (p->status != LIBUSB_TRANSFER_COMPLETED || p->actual_length < 2) continue;

        const uint8_t *buf = libusb_get_iso_packet_buffer_simple(xfer, i);
        uint8_t hlen = buf[0];
        uint8_t bfh = buf[1];
        if (hlen < 2 || hlen > p->actual_length) continue;
        if (bfh & 0x40) continue;

        int fid = bfh & 0x01;
        int eof = (bfh & 0x02) != 0;
        uint32_t dlen = p->actual_length - hlen;

        if (st->cur_fid != -1 && fid != st->cur_fid) {
            if (st->work_pos >= st->min_raw_bytes) {
                handle_complete_frame(st, (uint8_t)st->cur_fid);
            }
            st->work_pos = 0;
        }
        st->cur_fid = fid;

        if (dlen > 0 && st->work_pos + dlen <= st->work_cap) {
            memcpy(st->work_buf + st->work_pos, buf + hlen, dlen);
            st->work_pos += dlen;
        }

        if (eof) {
            if (st->work_pos >= st->min_raw_bytes) {
                handle_complete_frame(st, (uint8_t)fid);
            }
            st->work_pos = 0;
            st->cur_fid = -1;
        }
    }

    if (!g_stop) {
        if (libusb_submit_transfer(xfer) != 0) {
            st->active_xfers--;
        }
    } else {
        st->active_xfers--;
    }
}

static libusb_device_handle *open_candidate_device(libusb_context *ctx, const UvcStreamCandidate *cand) {
    libusb_device **list = NULL;
    ssize_t cnt = libusb_get_device_list(ctx, &list);
    if (cnt < 0) return NULL;

    libusb_device_handle *matched = NULL;
    for (ssize_t i = 0; i < cnt; i++) {
        libusb_device *dev = list[i];
        struct libusb_device_descriptor dd;
        if (libusb_get_device_descriptor(dev, &dd) != 0) continue;
        if (dd.idVendor == cand->vid && dd.idProduct == cand->pid) {
            uint8_t b = libusb_get_bus_number(dev);
            uint8_t a = libusb_get_device_address(dev);
            if ((b == cand->bus && a == cand->addr) || !matched) {
                libusb_device_handle *h = NULL;
                if (libusb_open(dev, &h) == 0 && h) {
                    if (matched) libusb_close(matched);
                    matched = h;
                    if (b == cand->bus && a == cand->addr) break;
                }
            }
        }
    }
    libusb_free_device_list(list, 1);
    return matched;
}

static int try_saved_candidate_fast(
    libusb_context *ctx,
    const SavedDevicePref *pref,
    int test_claim,
    UvcStreamCandidate *out_cand
) {
    if (!pref || !pref->valid || pref->vid == 0 || pref->pid == 0 || pref->vs_iface < 0) {
        return 0;
    }
    libusb_device **list = NULL;
    ssize_t cnt = libusb_get_device_list(ctx, &list);
    if (cnt < 0) return 0;

    int matched = 0;
    for (ssize_t idx = 0; idx < cnt && !matched; idx++) {
        libusb_device *dev = list[idx];
        struct libusb_device_descriptor dd;
        if (libusb_get_device_descriptor(dev, &dd) != 0) continue;
        if (dd.idVendor != pref->vid || dd.idProduct != pref->pid) continue;

        struct libusb_config_descriptor *cfg = NULL;
        if (libusb_get_active_config_descriptor(dev, &cfg) != 0 || !cfg) continue;

        VcGroup vc_groups[8];
        int vc_count = 0;
        const struct libusb_interface *target_vs = NULL;

        for (int i = 0; i < cfg->bNumInterfaces; i++) {
            const struct libusb_interface *ifc = &cfg->interface[i];
            for (int a = 0; a < ifc->num_altsetting; a++) {
                const struct libusb_interface_descriptor *d = &ifc->altsetting[a];
                if (d->bInterfaceClass == LIBUSB_CLASS_VIDEO && d->bInterfaceSubClass == 1) {
                    if (vc_count < 8 && d->extra && d->extra_length > 0) {
                        parse_vc_descriptors(d->extra, d->extra_length, d->bInterfaceNumber, &vc_groups[vc_count]);
                        vc_count++;
                    }
                } else if (d->bInterfaceClass == LIBUSB_CLASS_VIDEO && d->bInterfaceSubClass == 2 &&
                           d->bInterfaceNumber == pref->vs_iface) {
                    target_vs = ifc;
                }
            }
        }

        if (!target_vs) {
            libusb_free_config_descriptor(cfg);
            continue;
        }

        VsFormatPick fmt;
        memset(&fmt, 0, sizeof(fmt));
        uint8_t vs_ep = pref->vs_ep;
        for (int a = 0; a < target_vs->num_altsetting; a++) {
            const struct libusb_interface_descriptor *da = &target_vs->altsetting[a];
            if (da->extra && da->extra_length > 0) {
                scan_vs_formats(da->extra, da->extra_length, &fmt, &vs_ep);
            }
            if (vs_ep == 0 && da->bNumEndpoints > 0 && (da->endpoint[0].bEndpointAddress & 0x80)) {
                vs_ep = da->endpoint[0].bEndpointAddress;
            }
        }

        const VcGroup *owner_vc = NULL;
        for (int k = 0; k < vc_count; k++) {
            if (pref->vc_iface >= 0 && vc_groups[k].vc_iface == pref->vc_iface) {
                owner_vc = &vc_groups[k];
                break;
            }
            for (int j = 0; j < vc_groups[k].linked_count; j++) {
                if (vc_groups[k].linked_vs[j] == pref->vs_iface) {
                    owner_vc = &vc_groups[k];
                    break;
                }
            }
            if (owner_vc) break;
        }

        libusb_device_handle *h = NULL;
        int openable = (libusb_open(dev, &h) == 0 && h != NULL);
        int claimable = !test_claim;
        if (test_claim && openable) {
            if (libusb_claim_interface(h, pref->vs_iface) == 0) {
                claimable = 1;
                libusb_release_interface(h, pref->vs_iface);
            }
        }
        if (h) libusb_close(h);

        int true_ir_fmt = (fmt.pix_fmt == PIX_L8 || fmt.pix_fmt == PIX_Y16);
        int has_ms_xu = (owner_vc && owner_vc->has_ms_ir_xu);
        if (openable && claimable && fmt.found && (true_ir_fmt || has_ms_xu || pref->vs_iface >= 2)) {
            memset(out_cand, 0, sizeof(*out_cand));
            out_cand->vid = dd.idVendor;
            out_cand->pid = dd.idProduct;
            out_cand->bus = libusb_get_bus_number(dev);
            out_cand->addr = libusb_get_device_address(dev);
            out_cand->vc_iface = owner_vc ? owner_vc->vc_iface : (pref->vc_iface >= 0 ? pref->vc_iface : (pref->vs_iface > 0 ? pref->vs_iface - 1 : 0));
            out_cand->vs_iface = pref->vs_iface;
            out_cand->vs_ep = vs_ep;
            find_alt_for_payload(cfg, pref->vs_iface, vs_ep, 1024, &out_cand->best_alt, &out_cand->best_pkt_size);
            out_cand->format_index = fmt.format_index;
            out_cand->frame_index = fmt.frame_index;
            out_cand->frame_interval = fmt.frame_interval;
            out_cand->width = fmt.width;
            out_cand->height = fmt.height;
            out_cand->fps = fmt.fps;
            out_cand->bpp = fmt.bpp;
            out_cand->pix_fmt = fmt.pix_fmt;
            snprintf(out_cand->format_name, sizeof(out_cand->format_name), "%s", fmt.format_name);
            out_cand->ir_xu_unit = owner_vc ? owner_vc->ir_xu_unit : pref->ir_xu_unit;
            out_cand->ir_xu_cs = (owner_vc && owner_vc->has_ms_ir_xu) ? 9 : pref->ir_xu_cs;
            out_cand->openable = 1;
            out_cand->claimable = 1;
            out_cand->is_likely_ir = 1;
            matched = 1;
        }
        libusb_free_config_descriptor(cfg);
    }

    libusb_free_device_list(list, 1);
    return matched;
}

int main(int argc, char **argv) {
    int check_only = 0;
    int probe_only = 0;
    int scan_only = 0;
    int scan_json = 0;
    int save_cfg = 0;
    int reset_cfg = 0;
    int emit_all = 0;
    int max_frames = 0;
    long timeout_ms = 0;

    SavedDevicePref pref;
    load_saved_pref(&pref);

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--check") == 0) check_only = 1;
        else if (strcmp(argv[i], "--probe") == 0) probe_only = 1;
        else if (strcmp(argv[i], "--scan") == 0) scan_only = 1;
        else if (strcmp(argv[i], "--scan-json") == 0) { scan_only = 1; scan_json = 1; }
        else if (strcmp(argv[i], "--save-config") == 0) save_cfg = 1;
        else if (strcmp(argv[i], "--reset-config") == 0) reset_cfg = 1;
        else if (strcmp(argv[i], "--all") == 0) emit_all = 1;
        else if (strcmp(argv[i], "--stream") == 0) { /* default */ }
        else if (strcmp(argv[i], "--max-frames") == 0 && i + 1 < argc) max_frames = atoi(argv[++i]);
        else if (strcmp(argv[i], "--timeout-ms") == 0 && i + 1 < argc) timeout_ms = atol(argv[++i]);
        else if (strcmp(argv[i], "--vid") == 0 && i + 1 < argc) { pref.vid = (uint16_t)strtol(argv[++i], NULL, 0); pref.valid = 1; }
        else if (strcmp(argv[i], "--pid") == 0 && i + 1 < argc) { pref.pid = (uint16_t)strtol(argv[++i], NULL, 0); pref.valid = 1; }
        else if (strcmp(argv[i], "--vc") == 0 && i + 1 < argc) { pref.vc_iface = atoi(argv[++i]); }
        else if (strcmp(argv[i], "--vs") == 0 && i + 1 < argc) { pref.vs_iface = atoi(argv[++i]); pref.valid = 1; }
        else if (strcmp(argv[i], "--ep") == 0 && i + 1 < argc) { pref.vs_ep = (uint8_t)strtol(argv[++i], NULL, 0); }
    }

    if (reset_cfg) {
        char cfg_path[1024];
        resolve_ir_config_path(cfg_path, sizeof(cfg_path));
        unlink(cfg_path);
        memset(&pref, 0, sizeof(pref));
        pref.vc_iface = -1;
        pref.vs_iface = -1;
        pref.ir_xu_unit = -1;
        pref.ir_xu_cs = 9;
    }

    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);
    signal(SIGPIPE, SIG_IGN);

    libusb_context *ctx = NULL;
    if (libusb_init(&ctx) != 0) {
        fprintf(stderr, "ir_capture: libusb_init failed\n");
        return 1;
    }

    UvcStreamCandidate cands[MAX_STREAMS];
    UvcStreamCandidate fast_cand;
    int test_claim = !probe_only;
    int cand_count = 0;
    const UvcStreamCandidate *target = NULL;

    if (!scan_only && !save_cfg && pref.valid && try_saved_candidate_fast(ctx, &pref, !probe_only, &fast_cand)) {
        target = &fast_cand;
    } else {
        cand_count = discover_uvc_candidates(ctx, cands, MAX_STREAMS, test_claim);
        target = pick_target_candidate(cands, cand_count, &pref, !probe_only);
        if (!target && scan_only) {
            target = pick_target_candidate(cands, cand_count, &pref, 0);
        }
    }

    if (save_cfg && target && target->is_likely_ir) {
        save_ir_config(target);
    }

    if (scan_only) {
        if (scan_json) {
            print_scan_json(cands, cand_count, target);
        } else {
            char cfg_path[1024];
            resolve_ir_config_path(cfg_path, sizeof(cfg_path));
            print_scan_human(cands, cand_count, target, (save_cfg && target) ? cfg_path : NULL);
        }
        libusb_exit(ctx);
        return 0;
    }

    if (!target) {
        libusb_exit(ctx);
        return 1;
    }

    if (probe_only || check_only) {
        printf(
            "IR_CAMERA_OK %ux%u %04X:%04X IF#%d/%d\n",
            target->width, target->height, target->vid, target->pid,
            target->vc_iface, target->vs_iface
        );
        libusb_exit(ctx);
        return 0;
    }

    libusb_device_handle *h = open_candidate_device(ctx, target);
    if (!h) {
        libusb_exit(ctx);
        return 1;
    }

    if (libusb_claim_interface(h, target->vs_iface) != 0) {
        libusb_close(h);
        libusb_exit(ctx);
        return 1;
    }

    int vc_iface = (pref.valid && pref.vc_iface >= 0) ? pref.vc_iface : target->vc_iface;
    int vs_iface = target->vs_iface;
    uint8_t vs_ep = (pref.valid && pref.vs_ep != 0) ? pref.vs_ep : target->vs_ep;
    int xu_unit = (pref.valid && pref.ir_xu_unit >= 0) ? pref.ir_xu_unit : target->ir_xu_unit;
    int xu_cs = (pref.valid && pref.ir_xu_cs > 0) ? pref.ir_xu_cs : target->ir_xu_cs;

    uint8_t ctrl[48];
    memset(ctrl, 0, sizeof(ctrl));
    int plen = libusb_control_transfer(h, 0xA1, 0x87, 0x0100, (uint16_t)vs_iface, ctrl, sizeof(ctrl), 500);
    if (plen < 26) {
        memset(ctrl, 0, sizeof(ctrl));
        plen = libusb_control_transfer(h, 0xA1, 0x81, 0x0100, (uint16_t)vs_iface, ctrl, sizeof(ctrl), 500);
    }
    int probe_sizes[3] = {plen >= 26 ? plen : 48, 34, 26};
    int probe_ok = 0;
    for (int ps = 0; ps < 3; ps++) {
        int cur_len = probe_sizes[ps];
        if (ps > 0 && cur_len == probe_sizes[0]) continue;
        ctrl[2] = target->format_index;
        ctrl[3] = target->frame_index;
        uint32_t fi = target->frame_interval ? target->frame_interval : 666666;
        ctrl[4] = (uint8_t)(fi & 0xFF);
        ctrl[5] = (uint8_t)((fi >> 8) & 0xFF);
        ctrl[6] = (uint8_t)((fi >> 16) & 0xFF);
        ctrl[7] = (uint8_t)((fi >> 24) & 0xFF);

        if (libusb_control_transfer(h, 0x21, 0x01, 0x0100, (uint16_t)vs_iface, ctrl, (uint16_t)cur_len, 500) >= 0 &&
            libusb_control_transfer(h, 0xA1, 0x81, 0x0100, (uint16_t)vs_iface, ctrl, (uint16_t)cur_len, 500) >= 0 &&
            libusb_control_transfer(h, 0x21, 0x01, 0x0200, (uint16_t)vs_iface, ctrl, (uint16_t)cur_len, 500) >= 0) {
            probe_ok = 1;
            break;
        }
    }
    if (!probe_ok) {
        fprintf(stderr, "ir_capture: UVC Probe/Commit failed\n");
        libusb_release_interface(h, vs_iface);
        libusb_close(h);
        libusb_exit(ctx);
        return 2;
    }

    int alt = target->best_alt > 0 ? target->best_alt : 1;
    int pkt_size = target->best_pkt_size > 0 ? target->best_pkt_size : 1024;
    struct libusb_config_descriptor *cfg = NULL;
    if (libusb_get_active_config_descriptor(libusb_get_device(h), &cfg) == 0 && cfg) {
        uint32_t max_payload = read_le32(ctrl + 22);
        if (max_payload > 0) {
            find_alt_for_payload(cfg, vs_iface, vs_ep, max_payload, &alt, &pkt_size);
        }
        libusb_free_config_descriptor(cfg);
    }

    if (libusb_set_interface_alt_setting(h, vs_iface, alt) != 0) {
        fprintf(stderr, "ir_capture: failed to set alt=%d on IF#%d\n", alt, vs_iface);
        libusb_release_interface(h, vs_iface);
        libusb_close(h);
        libusb_exit(ctx);
        return 2;
    }

    if (xu_unit > 0 && xu_cs > 0) {
        uint8_t ir_on[4] = {1, 0, 0, 0};
        libusb_control_transfer(h, 0x21, 0x01, (uint16_t)(xu_cs << 8), (uint16_t)((xu_unit << 8) | vc_iface), ir_on, 4, 250);
    }

    uint32_t out_bytes = (uint32_t)target->width * (uint32_t)target->height;
    uint32_t min_raw_bytes = out_bytes;
    if (target->pix_fmt == PIX_YUY2 || target->pix_fmt == PIX_Y16) {
        min_raw_bytes = out_bytes * 2u;
    } else if (target->pix_fmt == PIX_NV12) {
        min_raw_bytes = (out_bytes * 3u) / 2u;
    }

    StreamState *st = (StreamState *)calloc(1, sizeof(StreamState));
    uint32_t cap_bytes = min_raw_bytes * 2u + 65536u;
    if (st) {
        st->width = target->width;
        st->height = target->height;
        st->out_bytes = out_bytes;
        st->min_raw_bytes = min_raw_bytes;
        st->pix_fmt = target->pix_fmt;
        st->work_cap = cap_bytes;
        st->work_buf = (uint8_t *)malloc(cap_bytes);
        st->first_buf = (uint8_t *)malloc(out_bytes);
        st->gray_scratch = (uint8_t *)malloc(out_bytes);
    }
    if (!st || !st->work_buf || !st->first_buf || !st->gray_scratch) {
        if (st) {
            free(st->work_buf);
            free(st->first_buf);
            free(st->gray_scratch);
            free(st);
        }
        if (xu_unit > 0 && xu_cs > 0) {
            uint8_t ir_off[4] = {0, 0, 0, 0};
            libusb_control_transfer(h, 0x21, 0x01, (uint16_t)(xu_cs << 8), (uint16_t)((xu_unit << 8) | vc_iface), ir_off, 4, 250);
        }
        libusb_set_interface_alt_setting(h, vs_iface, 0);
        libusb_release_interface(h, vs_iface);
        libusb_close(h);
        libusb_exit(ctx);
        return 1;
    }

    st->emit_all = emit_all;
    st->max_frames = max_frames;
    st->cur_fid = -1;
    st->first_fid = -1;
    st->locked_lit_fid = -1;

    struct libusb_transfer *xfers[IR_NUM_XFERS];
    uint8_t *bufs[IR_NUM_XFERS];
    for (int i = 0; i < IR_NUM_XFERS; i++) {
        xfers[i] = libusb_alloc_transfer(IR_PKTS_PER_XFER);
        bufs[i] = (uint8_t *)malloc((size_t)IR_PKTS_PER_XFER * (size_t)pkt_size);
        if (!xfers[i] || !bufs[i]) continue;
        libusb_fill_iso_transfer(
            xfers[i], h, vs_ep, bufs[i],
            IR_PKTS_PER_XFER * pkt_size, IR_PKTS_PER_XFER,
            iso_callback, st, 1000
        );
        libusb_set_iso_packet_lengths(xfers[i], (unsigned int)pkt_size);
        if (libusb_submit_transfer(xfers[i]) == 0) {
            st->active_xfers++;
        }
    }

    struct timeval t0;
    gettimeofday(&t0, NULL);
    struct timeval tv = {0, 15000};

    while (!g_stop && st->active_xfers > 0) {
        if (timeout_ms > 0 && elapsed_ms(&t0) >= timeout_ms) break;
        libusb_handle_events_timeout_completed(ctx, &tv, NULL);
    }

    g_stop = 1;
    for (int i = 0; i < IR_NUM_XFERS; i++) {
        if (xfers[i]) libusb_cancel_transfer(xfers[i]);
    }
    struct timeval t_cancel;
    gettimeofday(&t_cancel, NULL);
    while (st->active_xfers > 0 && elapsed_ms(&t_cancel) < 1200) {
        libusb_handle_events_timeout_completed(ctx, &tv, NULL);
    }

    if (xu_unit > 0 && xu_cs > 0) {
        uint8_t ir_off[4] = {0, 0, 0, 0};
        libusb_control_transfer(h, 0x21, 0x01, (uint16_t)(xu_cs << 8), (uint16_t)((xu_unit << 8) | vc_iface), ir_off, 4, 250);
    }
    libusb_set_interface_alt_setting(h, vs_iface, 0);

    for (int i = 0; i < IR_NUM_XFERS; i++) {
        if (st->active_xfers == 0 && xfers[i]) libusb_free_transfer(xfers[i]);
        free(bufs[i]);
    }
    free(st->work_buf);
    free(st->first_buf);
    free(st->gray_scratch);
    free(st);

    libusb_release_interface(h, vs_iface);
    libusb_close(h);
    libusb_exit(ctx);
    return 0;
}
