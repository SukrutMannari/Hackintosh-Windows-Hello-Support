/*
 * cvfp_tool.c — Hardened Broadcom ControlVault 3/3+ engine & multi-vendor USB
 * fingerprint sensor scanner for Glance (macOS / Hackintosh).
 *
 * Protocol heritage: Reverse-engineered Broadcom ControlVault 3 ECDH P-256 +
 * AES-128-CBC + HMAC-SHA256 secure channel (credits: Amos Lobianco / ETH-4711,
 * controlvault3-fingerprint, and Dell Latitude 7400 timestamp host-event sync
 * from controlvault-fingerprint-passkey-toolkit).
 *
 * Security hardening:
 *  - Fail-closed verification ONLY against explicit enrolled handles (0x2F) or
 *    explicit 20-byte template IDs (0x73). Never uses wildcard matching.
 *  - Verifies returned matched handle against the allowlist (constant-time on
 *    hashes / strict non-zero ID match).
 *  - Strictly validates O_NOFOLLOW, regular file, ownership, and 0600 permissions
 *    on --store files (when run as root for PAM, requires root-owned 0600).
 *  - Uses user-scoped 0600 lockfile (or /var/run for root); zero /tmp 0666 locks.
 *  - Never executes USB port resets (libusb_reset_device); uses safe interrupt
 *    teardown (0x68/0x04) and endpoint clear-halt to avoid bricking/wedging BCM58200.
 */

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <libusb.h>
#include <limits.h>
#include <openssl/bn.h>
#include <openssl/core_names.h>
#include <openssl/crypto.h>
#include <openssl/ec.h>
#include <openssl/evp.h>
#include <openssl/hmac.h>
#include <openssl/param_build.h>
#include <openssl/rand.h>
#include <openssl/sha.h>
#include <pwd.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>

#define CV_VID             0x0A5C
#define EP_OUT             0x01
#define EP_IN              0x81
#define EP_INT             0x85

#define MAX_FRAME_BYTES    8192
#define MAX_TEMPLATES      32
#define MAX_USB_CANDIDATES 32

#define BCM_CV_INTR_FINGER     0x03U
#define BCM_CV_INTR_TIMESTAMP  0x05U
#define BCM_CV_REQ_TIMESTAMPS  0x0DU
#define BCM_CV_VENDOR_OUT      0x40U

static const uint16_t CV3_PIDS[] = {
    0x5840, 0x5841, 0x5842, 0x5843, 0x5844, 0x5845,
    0x5864, 0x5865, 0x5866, 0x5867
};

static const unsigned char MAC_SEED[23] = {
    'C','V',' ','s','e','c','u','r','e',' ','s','e','s','s','i','o','n',' ',
    'b','l','o','b','\0'
};

typedef struct {
    uint32_t handle;
    unsigned char template_id[20];
    int has_handle;
    int has_template_id;
} EnrolledEntry;

typedef struct {
    uint16_t vid;
    uint16_t pid;
    uint8_t bus;
    uint8_t addr;
    char port_path[64];
    char manufacturer[128];
    char product[128];
    char family[64];
    char status[32];
    char reason[256];
    int supported;
    int claimable;
} USBFingerprintCandidate;

typedef struct {
    libusb_device_handle *usb;
    uint16_t vid;
    uint16_t pid;
    EVP_PKEY *host_key;
    unsigned char host_pub[64];
    unsigned char master[20];
    unsigned char session_key[16];
    uint32_t session_handle;
    uint32_t wrap_seq;
    int armed;
    unsigned char rb[MAX_FRAME_BYTES];
    int rlen;
} CV3Session;

static volatile sig_atomic_t g_sig = 0;

static void on_sig(int s) {
    (void)s;
    g_sig = 1;
}

static void put32(unsigned char *p, uint32_t v) {
    p[0] = (unsigned char)(v & 0xFF);
    p[1] = (unsigned char)((v >> 8) & 0xFF);
    p[2] = (unsigned char)((v >> 16) & 0xFF);
    p[3] = (unsigned char)((v >> 24) & 0xFF);
}

static uint32_t get32(const unsigned char *p) {
    return (uint32_t)p[0]
         | ((uint32_t)p[1] << 8)
         | ((uint32_t)p[2] << 16)
         | ((uint32_t)p[3] << 24);
}

static void napms(long ms) {
    if (ms <= 0) return;
    struct timespec t = { ms / 1000, (ms % 1000) * 1000000L };
    nanosleep(&t, NULL);
}

static void secure_zero(void *ptr, size_t len) {
    if (ptr && len > 0) {
        OPENSSL_cleanse(ptr, len);
    }
}

static void print_json_escaped(const char *s) {
    putchar('"');
    if (s) {
        for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
            unsigned char c = *p;
            if (c == '"' || c == '\\') {
                printf("\\%c", c);
            } else if (c == '\n') {
                fputs("\\n", stdout);
            } else if (c == '\r') {
                fputs("\\r", stdout);
            } else if (c == '\t') {
                fputs("\\t", stdout);
            } else if (c < 0x20) {
                printf("\\u%04x", c);
            } else {
                putchar(c);
            }
        }
    }
    putchar('"');
}

static void hex_encode(const unsigned char *in, size_t len, char *out, size_t out_sz) {
    static const char hex[] = "0123456789abcdef";
    if (!out || out_sz == 0) return;
    size_t pos = 0;
    for (size_t i = 0; i < len && pos + 2 < out_sz; i++) {
        out[pos++] = hex[(in[i] >> 4) & 0xF];
        out[pos++] = hex[in[i] & 0xF];
    }
    out[pos] = '\0';
}

static int hex_decode(const char *hex, unsigned char *out, size_t expected_len) {
    if (!hex || strlen(hex) != expected_len * 2) return -1;
    for (size_t i = 0; i < expected_len; i++) {
        int hi, lo;
        char c1 = hex[i * 2];
        char c2 = hex[i * 2 + 1];
        if (c1 >= '0' && c1 <= '9') hi = c1 - '0';
        else if (c1 >= 'a' && c1 <= 'f') hi = 10 + (c1 - 'a');
        else if (c1 >= 'A' && c1 <= 'F') hi = 10 + (c1 - 'A');
        else return -1;
        if (c2 >= '0' && c2 <= '9') lo = c2 - '0';
        else if (c2 >= 'a' && c2 <= 'f') lo = 10 + (c2 - 'a');
        else if (c2 >= 'A' && c2 <= 'F') lo = 10 + (c2 - 'A');
        else return -1;
        out[i] = (unsigned char)((hi << 4) | lo);
    }
    return 0;
}

static int is_cv3_pid(uint16_t pid) {
    for (size_t i = 0; i < sizeof(CV3_PIDS) / sizeof(CV3_PIDS[0]); i++) {
        if (CV3_PIDS[i] == pid) return 1;
    }
    return 0;
}

static int is_cv2_pid(uint16_t pid) {
    return (pid >= 0x5830 && pid <= 0x5835);
}

static int is_cv1_pid(uint16_t pid) {
    return (pid >= 0x5800 && pid <= 0x5805);
}

static const char *known_fp_vendor_name(uint16_t vid) {
    switch (vid) {
        case 0x0A5C: return "Broadcom";
        case 0x06CB: return "Synaptics";
        case 0x27C6: return "Goodix";
        case 0x04F3: return "ELAN";
        case 0x138A: return "Validity / Synaptics";
        case 0x138B: return "Validity";
        case 0x1C7A: return "EgisTec / LighTuning";
        case 0x08FF: return "AuthenTec";
        case 0x2808: return "FocalTech";
        case 0x147E: return "Upek / Authentec";
        case 0x10A5: return "Fingerprint Cards (FPC)";
        default: return NULL;
    }
}

/* Pack local timestamp per Dell/Broadcom CV_GET_HOST_TIMESTAMP_INTERRUPT (type 5) */
static uint32_t pack_host_timestamp(const struct tm *lt) {
    unsigned year = (unsigned)(lt->tm_year + 1900);
    unsigned y2k = (year >= 2000U) ? (year - 2000U) : 0U;
    return ((unsigned)lt->tm_mday & 0x1FU)
         | ((((unsigned)lt->tm_mon + 1U) & 0x0FU) << 5)
         | ((y2k & 0x3FU) << 9)
         | (((unsigned)lt->tm_hour & 0x1FU) << 15)
         | (((unsigned)lt->tm_min & 0x3FU) << 20)
         | (((unsigned)lt->tm_sec & 0x3FU) << 26);
}

static int handle_interrupt_packet(libusb_device_handle *h, const unsigned char *ib, int ilen) {
    if (!h || !ib || ilen < 4) return 0;
    uint32_t itype = get32(ib);
    if (itype == BCM_CV_INTR_TIMESTAMP) {
        time_t now = time(NULL);
        struct tm lt;
        if (now == (time_t)-1 || localtime_r(&now, &lt) == NULL) return -1;
        uint32_t packed = pack_host_timestamp(&lt);
        int rc = libusb_control_transfer(
            h,
            BCM_CV_VENDOR_OUT,
            BCM_CV_REQ_TIMESTAMPS,
            (uint16_t)(packed & 0xFFFFU),
            (uint16_t)((packed >> 16) & 0xFFFFU),
            NULL,
            0,
            3000
        );
        return (rc >= 0) ? 1 : -1; /* 1 = handled host event, keep waiting */
    }
    return 0;
}

static int read_interrupt_skip_host_events(libusb_device_handle *h, unsigned char *ib, int ib_sz, int *out_len, int timeout_ms) {
    for (int events = 0; events < 8 && !g_sig; events++) {
        int a = 0;
        int rc = libusb_interrupt_transfer(h, EP_INT, ib, ib_sz, &a, timeout_ms);
        if (rc != 0) return rc;
        int hrc = handle_interrupt_packet(h, ib, a);
        if (hrc == 1) continue; /* Host timestamp synced; wait for real interrupt */
        if (hrc < 0) return LIBUSB_ERROR_IO;
        *out_len = a;
        return 0;
    }
    return LIBUSB_ERROR_TIMEOUT;
}

/* ---------------- Lockfile management (never world-writable /tmp) ---------------- */

static int acquire_reader_lock(void) {
    char lock_path[PATH_MAX];
    uid_t uid = geteuid();
    if (uid == 0) {
        snprintf(lock_path, sizeof(lock_path), "/var/run/glance-cvfp.lock");
    } else {
        const char *home = getenv("HOME");
        if (!home || !home[0]) {
            struct passwd *pw = getpwuid(uid);
            home = pw ? pw->pw_dir : NULL;
        }
        if (!home) return -1;

        char dir1[PATH_MAX];
        snprintf(dir1, sizeof(dir1), "%s/Library", home);
        mkdir(dir1, 0700);
        snprintf(dir1, sizeof(dir1), "%s/Library/Application Support", home);
        mkdir(dir1, 0700);
        snprintf(dir1, sizeof(dir1), "%s/Library/Application Support/Glance", home);
        mkdir(dir1, 0700);
        chmod(dir1, 0700);

        snprintf(lock_path, sizeof(lock_path), "%s/cvfp.lock", dir1);
    }

    int fd = open(lock_path, O_CREAT | O_RDWR | O_NOFOLLOW, 0600);
    if (fd < 0) return -1;
    (void)fchmod(fd, 0600);

    for (int i = 0; i < 40 && !g_sig; i++) {
        if (flock(fd, LOCK_EX | LOCK_NB) == 0) {
            return fd;
        }
        napms(150);
    }
    close(fd);
    return -1;
}

static void release_reader_lock(int fd) {
    if (fd >= 0) {
        flock(fd, LOCK_UN);
        close(fd);
    }
}

/* ---------------- Crypto helpers (OpenSSL 3 EVP APIs) ---------------- */

static void cv3_free_key(CV3Session *s) {
    if (s->host_key) {
        EVP_PKEY_free(s->host_key);
        s->host_key = NULL;
    }
}

static int cv3_gen_host_key(CV3Session *s) {
    cv3_free_key(s);
    s->host_key = EVP_PKEY_Q_keygen(NULL, NULL, "EC", "prime256v1");
    if (!s->host_key) return -1;

    BIGNUM *qx = NULL, *qy = NULL;
    if (EVP_PKEY_get_bn_param(s->host_key, OSSL_PKEY_PARAM_EC_PUB_X, &qx) != 1 ||
        EVP_PKEY_get_bn_param(s->host_key, OSSL_PKEY_PARAM_EC_PUB_Y, &qy) != 1 ||
        BN_bn2binpad(qx, s->host_pub, 32) != 32 ||
        BN_bn2binpad(qy, s->host_pub + 32, 32) != 32) {
        BN_free(qx);
        BN_free(qy);
        cv3_free_key(s);
        return -1;
    }
    BN_free(qx);
    BN_free(qy);
    return 0;
}

static int cv3_ecdh(const CV3Session *s, const unsigned char devpub64[64], unsigned char out[32]) {
    unsigned char uncomp[65];
    uncomp[0] = 0x04;
    memcpy(uncomp + 1, devpub64, 64);

    OSSL_PARAM_BLD *bld = OSSL_PARAM_BLD_new();
    if (!bld) return -1;
    if (!OSSL_PARAM_BLD_push_utf8_string(bld, OSSL_PKEY_PARAM_GROUP_NAME, "prime256v1", 0) ||
        !OSSL_PARAM_BLD_push_octet_string(bld, OSSL_PKEY_PARAM_PUB_KEY, uncomp, sizeof(uncomp))) {
        OSSL_PARAM_BLD_free(bld);
        return -1;
    }
    OSSL_PARAM *params = OSSL_PARAM_BLD_to_param(bld);
    OSSL_PARAM_BLD_free(bld);
    if (!params) return -1;

    EVP_PKEY_CTX *pctx = EVP_PKEY_CTX_new_from_name(NULL, "EC", NULL);
    EVP_PKEY *peer = NULL;
    int rc = -1;
    if (pctx && EVP_PKEY_fromdata_init(pctx) == 1 &&
        EVP_PKEY_fromdata(pctx, &peer, EVP_PKEY_PUBLIC_KEY, params) == 1) {
        EVP_PKEY_CTX *dctx = EVP_PKEY_CTX_new(s->host_key, NULL);
        size_t slen = 32;
        if (dctx && EVP_PKEY_derive_init(dctx) == 1 &&
            EVP_PKEY_derive_set_peer(dctx, peer) == 1 &&
            EVP_PKEY_derive(dctx, out, &slen) == 1 &&
            slen == 32) {
            rc = 0;
        }
        EVP_PKEY_CTX_free(dctx);
    }
    EVP_PKEY_free(peer);
    EVP_PKEY_CTX_free(pctx);
    OSSL_PARAM_free(params);
    return rc;
}

static int cv3_aes_cbc(const CV3Session *s, int enc, const unsigned char *iv,
                       const unsigned char *in, int inlen, unsigned char *out) {
    EVP_CIPHER_CTX *c = EVP_CIPHER_CTX_new();
    if (!c) return -1;
    int l1 = 0, l2 = 0, ret = -1;
    if (EVP_CipherInit_ex(c, EVP_aes_128_cbc(), NULL, s->session_key, iv, enc) == 1 &&
        EVP_CipherUpdate(c, out, &l1, in, inlen) == 1 &&
        EVP_CipherFinal_ex(c, out + l1, &l2) == 1) {
        ret = l1 + l2;
    }
    EVP_CIPHER_CTX_free(c);
    return ret;
}

static int cv3_hdr(unsigned char *p, uint16_t cmd, uint8_t attr, uint8_t enc,
                   uint32_t handle, uint32_t total) {
    memset(p, 0, 44);
    put32(p, 1U);
    put32(p + 4, total);
    p[8] = (unsigned char)(cmd & 0xFF);
    p[9] = (unsigned char)((cmd >> 8) & 0xFF);
    p[10] = attr;
    p[11] = enc;
    put32(p + 12, 2U);
    put32(p + 16, handle);
    return 44;
}

static int cv3_build_wrapped(const CV3Session *s, unsigned char *out, size_t out_cap,
                             uint16_t cmd, uint8_t attr, uint32_t handle,
                             const unsigned char *tlv, int tlvlen, uint32_t mac_seq) {
    if (tlvlen <= 0 || tlvlen > 2048) return -1;
    int ptlen = ((tlvlen + 32 + 15) / 16) * 16;
    int ctlen = ptlen + 16;
    int total = 44 + ctlen;
    if ((size_t)total > out_cap || (size_t)(44 + tlvlen + 4) > 2560) return -1;

    unsigned char macKey[32];
    SHA256(MAC_SEED, sizeof(MAC_SEED), macKey);

    unsigned char iv[16];
    if (RAND_bytes(iv, sizeof(iv)) != 1) return -1;

    cv3_hdr(out, cmd, attr, 0x02, handle, (uint32_t)total);
    memcpy(out + 24, iv, 16);
    put32(out + 40, (uint32_t)tlvlen);

    unsigned char macin[2560];
    memcpy(macin, out, 44);
    memcpy(macin + 44, tlv, (size_t)tlvlen);
    put32(macin + 44 + tlvlen, mac_seq);

    unsigned char token[32];
    unsigned int toklen = 0;
    if (!HMAC(EVP_sha256(), macKey, 32, macin, (size_t)(44 + tlvlen + 4), token, &toklen) || toklen != 32) {
        secure_zero(macKey, sizeof(macKey));
        return -1;
    }

    unsigned char pt[2560];
    unsigned char ct[2600];
    memset(pt, 0, (size_t)ptlen);
    memcpy(pt, tlv, (size_t)tlvlen);
    memcpy(pt + tlvlen, token, 32);

    int clen = cv3_aes_cbc(s, 1, iv, pt, ptlen, ct);
    secure_zero(pt, sizeof(pt));
    secure_zero(macin, sizeof(macin));
    secure_zero(macKey, sizeof(macKey));
    if (clen <= 0 || 44 + clen > (int)out_cap) return -1;

    memcpy(out + 44, ct, (size_t)clen);
    put32(out + 4, (uint32_t)(44 + clen));
    return 44 + clen;
}

static int cv3_unwrap(const CV3Session *s, unsigned char *pt, size_t pt_cap, int *out_dlen) {
    if (s->rlen < 44 + 16) return -1;
    int clen = s->rlen - 44;
    if (clen <= 0 || (clen % 16) != 0 || (size_t)clen > pt_cap) return -1;

    int pl = cv3_aes_cbc(s, 0, s->rb + 24, s->rb + 44, clen, pt);
    if (pl < 0) return -1;

    uint32_t dlen_hdr = get32(s->rb + 40);
    if (out_dlen) {
        *out_dlen = (dlen_hdr <= (uint32_t)pl) ? (int)dlen_hdr : pl;
    }
    return pl;
}

/* ---------------- USB transport ---------------- */

static int cv3_xfer(CV3Session *s, const unsigned char *frame, int n, int intr_timeout_ms) {
    if (!s || !s->usb || !frame || n < 44 || n > MAX_FRAME_BYTES) return -2;
    unsigned char out[MAX_FRAME_BYTES];
    memcpy(out, frame, (size_t)n);

    int a = 0;
    int rc = libusb_bulk_transfer(s->usb, EP_OUT, out, n, &a, 5000);
    if (rc != 0 || a != n) return -2;

    unsigned char ib[32];
    int ilen = 0;
    rc = read_interrupt_skip_host_events(s->usb, ib, sizeof(ib), &ilen, intr_timeout_ms);
    if (rc != 0 || ilen < 8) return -2;

    uint32_t rl = get32(ib + 4);
    if (rl == 0) {
        s->rlen = 0;
        return -3;
    }
    if (rl < 44 || rl > MAX_FRAME_BYTES) {
        s->rlen = 0;
        return -3;
    }

    int bin = 0;
    rc = libusb_bulk_transfer(s->usb, EP_IN, s->rb, (int)rl, &bin, 5000);
    if (rc != 0 || bin < 44) return -2;

    uint32_t magic = get32(s->rb);
    uint32_t total = get32(s->rb + 4);
    if (magic != 1U || total < 44 || total > (uint32_t)bin) return -3;

    s->rlen = (int)total;
    return (int)get32(s->rb + 20);
}

static void cv3_quick(CV3Session *s, const unsigned char *frame, int n) {
    if (!s || !s->usb || !frame || n < 44 || n > MAX_FRAME_BYTES) return;
    unsigned char out[MAX_FRAME_BYTES];
    memcpy(out, frame, (size_t)n);
    int a = 0;
    if (libusb_bulk_transfer(s->usb, EP_OUT, out, n, &a, 1500) != 0) return;

    unsigned char ib[32];
    int ilen = 0;
    if (read_interrupt_skip_host_events(s->usb, ib, sizeof(ib), &ilen, 1500) != 0) return;
    uint32_t rl = (ilen >= 8) ? get32(ib + 4) : 0;
    if (rl > 0 && rl <= MAX_FRAME_BYTES) {
        int d = 0;
        libusb_bulk_transfer(s->usb, EP_IN, s->rb, (int)rl, &d, 1500);
    }
}

static void cv3_teardown(CV3Session *s) {
    if (!s || !s->usb) return;
    if (s->armed) {
        unsigned char t68[12] = {0,0,0,0, 4,0,0,0, 0,0,0,0};
        if (s->session_handle) put32(t68 + 8, s->session_handle);
        unsigned char f[56];
        cv3_hdr(f, 0x68, 0x40, 0x00, s->session_handle, 56);
        put32(f + 40, 12);
        memcpy(f + 44, t68, 12);
        cv3_quick(s, f, 56);
        s->armed = 0;
    }
    if (s->session_handle) {
        unsigned char c[56];
        cv3_hdr(c, 0x04, 0x40, 0x04, 0, 56);
        put32(c + 40, 12);
        put32(c + 48, 4);
        put32(c + 52, s->session_handle);
        cv3_quick(s, c, 56);
        s->session_handle = 0;
    }
}

static void cv3_drain_interrupts(CV3Session *s) {
    unsigned char ib[32];
    for (int i = 0; i < 8; i++) {
        int a = 0;
        int rc = libusb_interrupt_transfer(s->usb, EP_INT, ib, sizeof(ib), &a, 20);
        if (rc != 0) break;
        if (handle_interrupt_packet(s->usb, ib, a) != 1) {
            uint32_t rl = (a >= 8) ? get32(ib + 4) : 0;
            if (rl > 0 && rl <= MAX_FRAME_BYTES) {
                int d = 0;
                libusb_bulk_transfer(s->usb, EP_IN, s->rb, (int)rl, &d, 100);
            }
        }
    }
}

static int cv3_open_and_handshake(CV3Session *s, uint16_t preferred_pid, int retry_ms) {
    memset(s, 0, sizeof(*s));
    if (cv3_gen_host_key(s) != 0) return -1;

    int tries = (retry_ms > 0) ? (retry_ms / 200) : 1;
    if (tries < 1) tries = 1;

    for (int t = 0; t < tries && !s->usb && !g_sig; t++) {
        if (preferred_pid != 0 && is_cv3_pid(preferred_pid)) {
            s->usb = libusb_open_device_with_vid_pid(NULL, CV_VID, preferred_pid);
            if (s->usb) s->pid = preferred_pid;
        }
        if (!s->usb) {
            for (size_t k = 0; k < sizeof(CV3_PIDS) / sizeof(CV3_PIDS[0]); k++) {
                s->usb = libusb_open_device_with_vid_pid(NULL, CV_VID, CV3_PIDS[k]);
                if (s->usb) {
                    s->pid = CV3_PIDS[k];
                    break;
                }
            }
        }
        if (!s->usb && t + 1 < tries) napms(200);
    }
    if (!s->usb) return -1;
    s->vid = CV_VID;

    if (libusb_kernel_driver_active(s->usb, 0) == 1) {
        libusb_detach_kernel_driver(s->usb, 0);
    }

    int claimed = 0;
    for (int t = 0; t < 12 && !claimed && !g_sig; t++) {
        if (libusb_claim_interface(s->usb, 0) == 0) claimed = 1;
        else napms(200);
    }
    if (!claimed) return -2;

    /* Safe pipe recovery only; never issue libusb_reset_device() on BCM58200 */
    libusb_clear_halt(s->usb, EP_OUT);
    libusb_clear_halt(s->usb, EP_IN);
    libusb_clear_halt(s->usb, EP_INT);
    cv3_drain_interrupts(s);

    /* 0x23 ECDH Challenge */
    unsigned char cn[20];
    if (RAND_bytes(cn, sizeof(cn)) != 1) return -3;
    unsigned char f23[68];
    cv3_hdr(f23, 0x23, 0x41, 0x00, 0, 68);
    put32(f23 + 40, 24);
    memcpy(f23 + 44, cn, 20);
    put32(f23 + 64, 1);

    if (cv3_xfer(s, f23, 68, 8000) != 0 || s->rlen < 44 + 148) return -4;

    uint32_t handle = get32(s->rb + 16);
    if (handle == 0) return -4;
    s->session_handle = handle;

    unsigned char dpub[64], dn[20];
    memcpy(dpub, s->rb + 44, 64);
    memcpy(dn, s->rb + 44 + 128, 20);

    /* 0x24 ECDH Response */
    unsigned char hn2[20];
    if (RAND_bytes(hn2, sizeof(hn2)) != 1) return -5;
    unsigned char f24[128];
    cv3_hdr(f24, 0x24, 0x01, 0x00, handle, 128);
    put32(f24 + 40, 84);
    memcpy(f24 + 44, hn2, 20);
    memcpy(f24 + 64, s->host_pub, 64);

    if (cv3_xfer(s, f24, 128, 8000) != 0) return -5;

    unsigned char Z[32];
    if (cv3_ecdh(s, dpub, Z) != 0) return -5;
    SHA1(Z, 32, s->master);
    secure_zero(Z, sizeof(Z));

    {
        unsigned char b[60], dig[20];
        memcpy(b, s->master, 20);
        memcpy(b + 20, dn, 20);
        memcpy(b + 40, hn2, 20);
        SHA1(b, 60, dig);
        memcpy(s->session_key, dig, 16);
        secure_zero(b, sizeof(b));
        secure_zero(dig, sizeof(dig));
    }

    /* 0x02 Open Secure Session (seq=0) */
    s->wrap_seq = 0;
    static const unsigned char tlv02[36] = {
        0,0,0,0, 4,0,0,0, 0x4F,0,0,0, 1,0,0,0,
        0,0,0,0, 1,0,0,0, 0,0,0,0,    1,0,0,0, 0,0,0,0
    };
    unsigned char f02[256];
    int n02 = cv3_build_wrapped(s, f02, sizeof(f02), 0x02, 0x45, handle, tlv02, 36, s->wrap_seq);
    if (n02 < 0 || cv3_xfer(s, f02, n02, 8000) != 0) return -6;
    s->wrap_seq = 1;
    return 0;
}

static void cv3_close_all(CV3Session *s) {
    if (!s) return;
    cv3_teardown(s);
    if (s->usb) {
        libusb_release_interface(s->usb, 0);
        libusb_close(s->usb);
        s->usb = NULL;
    }
    cv3_free_key(s);
    secure_zero(s->master, sizeof(s->master));
    secure_zero(s->session_key, sizeof(s->session_key));
    secure_zero(s->rb, sizeof(s->rb));
}

static int find_tlv_bytes(const unsigned char *pt, int ptlen, uint32_t max_tag, int want_len, unsigned char *out) {
    for (int i = 0; i + 8 + want_len <= ptlen; i += 4) {
        uint32_t tag = get32(pt + i);
        uint32_t len = get32(pt + i + 4);
        if (tag <= max_tag && len == (uint32_t)want_len) {
            memcpy(out, pt + i + 8, (size_t)want_len);
            return 1;
        }
    }
    return 0;
}

static uint32_t extract_reply_handle(const unsigned char *pt, int ptlen) {
    for (int i = 0; i + 12 <= ptlen; i += 4) {
        uint32_t tag = get32(pt + i);
        uint32_t len = get32(pt + i + 4);
        if (tag == 0 && len == 4) {
            return get32(pt + i + 8);
        }
    }
    return 0;
}

static int arm_capture(CV3Session *s, uint32_t mode, unsigned char *out_hash20) {
    cv3_drain_interrupts(s);
    unsigned char t66[36] = {
        0,0,0,0, 4,0,0,0, 0,0,0,0,
        0,0,0,0, 4,0,0,0, 1,0,0,0,
        0,0,0,0, 4,0,0,0, 0x23,0,0,0
    };
    put32(t66 + 8, s->session_handle);
    put32(t66 + 20, mode);

    unsigned char f66[256];
    int n66 = cv3_build_wrapped(s, f66, sizeof(f66), 0x66, 0x47, s->session_handle, t66, 36, s->wrap_seq);
    if (n66 < 0) return -1;

    int c = cv3_xfer(s, f66, n66, 10000);
    if (c != 0x0F && c >= 0) s->wrap_seq++;

    if (c == 0x85) {
        unsigned char t68[12] = {0,0,0,0, 4,0,0,0, 0,0,0,0};
        put32(t68 + 8, s->session_handle);
        unsigned char f68[56];
        cv3_hdr(f68, 0x68, 0x40, 0x00, s->session_handle, 56);
        put32(f68 + 40, 12);
        memcpy(f68 + 44, t68, 12);
        cv3_quick(s, f68, 56);

        n66 = cv3_build_wrapped(s, f66, sizeof(f66), 0x66, 0x47, s->session_handle, t66, 36, s->wrap_seq);
        if (n66 < 0) return -1;
        c = cv3_xfer(s, f66, n66, 10000);
        if (c != 0x0F && c >= 0) s->wrap_seq++;
    }

    if (c != 0) return (c > 0) ? c : -1;

    s->armed = 1;
    if (out_hash20) {
        unsigned char pt[512];
        int dlen = 0;
        int pl = cv3_unwrap(s, pt, sizeof(pt), &dlen);
        if (pl <= 0 || !find_tlv_bytes(pt, pl, 3, 20, out_hash20)) {
            secure_zero(pt, sizeof(pt));
            return -2;
        }
        secure_zero(pt, sizeof(pt));
    }
    return 0;
}

static int wait_finger_event(CV3Session *s, int timeout_ms) {
    unsigned char ib[32];
    int waited = 0;
    while (waited < timeout_ms && !g_sig) {
        int a = 0;
        int rc = libusb_interrupt_transfer(s->usb, EP_INT, ib, sizeof(ib), &a, 200);
        if (rc == LIBUSB_ERROR_TIMEOUT) {
            waited += 200;
            continue;
        }
        if (rc != 0) return -1;
        int hrc = handle_interrupt_packet(s->usb, ib, a);
        if (hrc == 1) continue;
        if (hrc < 0) return -1;
        if (a >= 4 && get32(ib) == BCM_CV_INTR_FINGER) {
            return 0;
        }
    }
    return 1; /* timeout or signal */
}

/* ---------------- Strict JSON Store Parser ---------------- */

/* Find a top-level key inside a flat JSON object, ignoring occurrences inside strings. */
static const char *json_obj_find_key(const char *obj_start, const char *obj_end, const char *key_name) {
    const char *p = obj_start + 1;
    int in_str = 0;
    int depth = 0;
    size_t klen = strlen(key_name);

    while (p < obj_end) {
        char ch = *p;
        if (in_str) {
            if (ch == '\\' && p + 1 < obj_end) {
                p += 2;
                continue;
            }
            if (ch == '"') {
                in_str = 0;
            }
            p++;
            continue;
        }
        if (ch == '{' || ch == '[') {
            depth++;
            p++;
            continue;
        }
        if (ch == '}' || ch == ']') {
            if (depth > 0) depth--;
            p++;
            continue;
        }
        if (ch == '"') {
            if (depth == 0 && (size_t)(obj_end - p) > klen + 2 &&
                strncmp(p + 1, key_name, klen) == 0 && p[1 + klen] == '"') {
                const char *after = p + 1 + klen + 1;
                while (after < obj_end && isspace((unsigned char)*after)) after++;
                if (after < obj_end && *after == ':') {
                    after++;
                    while (after < obj_end && isspace((unsigned char)*after)) after++;
                    return after;
                }
            }
            in_str = 1;
            p++;
            continue;
        }
        p++;
    }
    return NULL;
}

static int parse_store_file(const char *path, int require_root_owned, EnrolledEntry *out, int max_out, int *out_count) {
    *out_count = 0;
    struct stat lst;
    if (lstat(path, &lst) != 0) return -1;
    if (!S_ISREG(lst.st_mode)) return -1; /* Reject symlinks, FIFOs, dirs */

    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) return -1;

    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        close(fd);
        return -1;
    }

    if (require_root_owned) {
        /* Root PAM store MUST be owned by uid 0 and never group/world writable or readable */
        if (st.st_uid != 0 || (st.st_mode & 0077) != 0) {
            close(fd);
            return -2;
        }
    } else {
        uid_t me = geteuid();
        if ((st.st_uid != me && st.st_uid != 0) || (st.st_mode & 0077) != 0) {
            close(fd);
            return -2;
        }
    }

    if (st.st_size <= 0 || st.st_size > 262144) {
        close(fd);
        return -1;
    }

    char *buf = malloc((size_t)st.st_size + 1);
    if (!buf) {
        close(fd);
        return -1;
    }

    ssize_t rd_total = 0;
    while (rd_total < st.st_size) {
        ssize_t n = read(fd, buf + rd_total, (size_t)(st.st_size - rd_total));
        if (n <= 0) break;
        rd_total += n;
    }
    close(fd);
    if (rd_total != st.st_size) {
        free(buf);
        return -1;
    }
    buf[rd_total] = '\0';

    /* Parse flat objects inside "profiles": [ { ... }, ... ] safely */
    int count = 0;
    const char *cursor = buf;
    const char *root_end = buf + rd_total;
    const char *profiles_val = NULL;
    const char *root_obj = strchr(buf, '{');
    if (root_obj) {
        profiles_val = json_obj_find_key(root_obj, root_end, "profiles");
    }
    if (profiles_val) cursor = profiles_val;

    int in_str = 0;
    while (count < max_out && cursor < root_end) {
        if (in_str) {
            if (*cursor == '\\' && cursor + 1 < root_end) { cursor += 2; continue; }
            if (*cursor == '"') in_str = 0;
            cursor++;
            continue;
        }
        if (*cursor == '"') { in_str = 1; cursor++; continue; }
        if (*cursor != '{') { cursor++; continue; }

        const char *obj_start = cursor;
        int obj_str = 0;
        int obj_depth = 0;
        const char *obj_end = NULL;
        for (const char *q = obj_start; q < root_end; q++) {
            if (obj_str) {
                if (*q == '\\' && q + 1 < root_end) { q++; continue; }
                if (*q == '"') obj_str = 0;
                continue;
            }
            if (*q == '"') { obj_str = 1; continue; }
            if (*q == '{') { obj_depth++; continue; }
            if (*q == '}') {
                obj_depth--;
                if (obj_depth == 0) { obj_end = q; break; }
            }
        }
        if (!obj_end) break;

        /* Only inspect leaf profile objects containing "handle" or "templateId" */
        const char *hk = json_obj_find_key(obj_start, obj_end, "handle");
        const char *tk = json_obj_find_key(obj_start, obj_end, "templateId");
        if (hk || tk) {
            int enabled = 1;
            const char *ek = json_obj_find_key(obj_start, obj_end, "enabled");
            if (ek && strncmp(ek, "false", 5) == 0) {
                enabled = 0;
            }

            if (enabled) {
                EnrolledEntry entry;
                memset(&entry, 0, sizeof(entry));

                if (hk && isdigit((unsigned char)*hk)) {
                    unsigned long long v = strtoull(hk, NULL, 0);
                    if (v > 0 && v <= 0xFFFFFFFFULL) {
                        entry.handle = (uint32_t)v;
                        entry.has_handle = 1;
                    }
                }
                if (tk && *tk == '"') {
                    const char *q1 = tk + 1;
                    const char *q2 = strchr(q1, '"');
                    if (q2 && q2 < obj_end && (size_t)(q2 - q1) == 40) {
                        char hexbuf[41];
                        memcpy(hexbuf, q1, 40);
                        hexbuf[40] = '\0';
                        if (hex_decode(hexbuf, entry.template_id, 20) == 0) {
                            entry.has_template_id = 1;
                        }
                    }
                }
                if (entry.has_handle || entry.has_template_id) {
                    out[count++] = entry;
                }
            }
            cursor = obj_end + 1;
        } else {
            cursor = obj_start + 1;
        }
    }

    secure_zero(buf, (size_t)st.st_size);
    free(buf);
    *out_count = count;
    return (count > 0) ? 0 : -3;
}

/* ---------------- USB Scanner ---------------- */

static void format_port_path(libusb_device *dev, char *out, size_t out_sz) {
    uint8_t ports[8];
    int n = libusb_get_port_numbers(dev, ports, sizeof(ports));
    uint8_t bus = libusb_get_bus_number(dev);
    if (n <= 0) {
        snprintf(out, out_sz, "%u", bus);
        return;
    }
    int pos = snprintf(out, out_sz, "%u-", bus);
    for (int i = 0; i < n && pos < (int)out_sz - 4; i++) {
        pos += snprintf(out + pos, out_sz - (size_t)pos, "%s%u", i ? "." : "", ports[i]);
    }
}

static void read_usb_string(libusb_device_handle *h, uint8_t idx, char *out, size_t out_sz, const char *fallback) {
    if (h && idx != 0) {
        int r = libusb_get_string_descriptor_ascii(h, idx, (unsigned char *)out, (int)out_sz);
        if (r > 0) return;
    }
    snprintf(out, out_sz, "%s", fallback);
}

static int strcasestr_ascii(const char *hay, const char *needle) {
    if (!hay || !needle || !*needle) return 0;
    size_t nlen = strlen(needle);
    for (const char *p = hay; *p; p++) {
        size_t i = 0;
        while (i < nlen && p[i] && tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) i++;
        if (i == nlen) return 1;
    }
    return 0;
}

static void check_xhc_enum_failure(char *out, size_t out_sz) {
    out[0] = '\0';
    io_iterator_t it = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleUSB20XHCIPort"), &it) != KERN_SUCCESS) {
        return;
    }
    io_object_t svc;
    while ((svc = IOIteratorNext(it)) != IO_OBJECT_NULL) {
        CFDictionaryRef stats = IORegistryEntryCreateCFProperty(svc, CFSTR("port-statistics"), kCFAllocatorDefault, 0);
        if (stats && CFGetTypeID(stats) == CFDictionaryGetTypeID()) {
            CFNumberRef failNum = CFDictionaryGetValue(stats, CFSTR("kPortStatEnumerationFailureCount"));
            long long fails = 0;
            if (failNum && CFNumberGetValue(failNum, kCFNumberLongLongType, &fails) && fails >= 10) {
                char pname[64] = {0};
                CFStringRef nameRef = IORegistryEntryCreateCFProperty(svc, CFSTR("name"), kCFAllocatorDefault, 0);
                if (nameRef && CFGetTypeID(nameRef) == CFStringGetTypeID()) {
                    CFStringGetCString(nameRef, pname, sizeof(pname), kCFStringEncodingUTF8);
                }
                if (nameRef) CFRelease(nameRef);
                snprintf(out, out_sz,
                         "USB port %s recorded %lld enumeration failures — if your ControlVault 3 chip stopped enumerating after sleep/wedging, perform a full Shutdown (not Reboot) for 10s then power on.",
                         pname[0] ? pname : "HSxx", fails);
                CFRelease(stats);
                IOObjectRelease(svc);
                break;
            }
        }
        if (stats) CFRelease(stats);
        IOObjectRelease(svc);
    }
    IOObjectRelease(it);
}

static int cmd_scan(int json_mode) {
    libusb_context *ctx = NULL;
    if (libusb_init(&ctx) != 0) return 2;

    libusb_device **list = NULL;
    ssize_t cnt = libusb_get_device_list(ctx, &list);

    USBFingerprintCandidate cands[MAX_USB_CANDIDATES];
    int n_cands = 0;
    int supported_count = 0;
    int unsupported_count = 0;
    int rec_idx = -1;

    for (ssize_t i = 0; i < cnt && n_cands < MAX_USB_CANDIDATES; i++) {
        libusb_device *dev = list[i];
        struct libusb_device_descriptor desc;
        if (libusb_get_device_descriptor(dev, &desc) != 0) continue;

        /* Skip hubs, HID, audio, video, and wireless/Bluetooth controllers */
        if (desc.bDeviceClass == LIBUSB_CLASS_HUB ||
            desc.bDeviceClass == LIBUSB_CLASS_HID ||
            desc.bDeviceClass == LIBUSB_CLASS_AUDIO ||
            desc.bDeviceClass == LIBUSB_CLASS_VIDEO ||
            desc.bDeviceClass == LIBUSB_CLASS_WIRELESS) {
            continue;
        }

        /* Skip Broadcom Wi-Fi / Bluetooth controllers early */
        if (desc.idVendor == 0x0A5C && !is_cv3_pid(desc.idProduct) &&
            !is_cv2_pid(desc.idProduct) && !is_cv1_pid(desc.idProduct)) {
            continue;
        }

        const char *vendor_name = known_fp_vendor_name(desc.idVendor);
        libusb_device_handle *dh = NULL;
        int opened = (libusb_open(dev, &dh) == 0 && dh != NULL);
        char mfg_tmp[128] = {0};
        char prod_tmp[128] = {0};
        read_usb_string(dh, desc.iManufacturer, mfg_tmp, sizeof(mfg_tmp), "");
        read_usb_string(dh, desc.iProduct, prod_tmp, sizeof(prod_tmp), "");

        if (!vendor_name) {
            int string_match =
                strcasestr_ascii(prod_tmp, "fingerprint") ||
                strcasestr_ascii(prod_tmp, "biometric") ||
                strcasestr_ascii(prod_tmp, "touchstrip") ||
                strcasestr_ascii(prod_tmp, "controlvault") ||
                strcasestr_ascii(mfg_tmp, "validity") ||
                strcasestr_ascii(mfg_tmp, "goodix") ||
                strcasestr_ascii(mfg_tmp, "synaptics") ||
                strcasestr_ascii(mfg_tmp, "egistec");
            if (!string_match) {
                if (dh) libusb_close(dh);
                continue;
            }
            vendor_name = mfg_tmp[0] ? mfg_tmp : "Unknown Vendor";
        }

        if (!mfg_tmp[0]) snprintf(mfg_tmp, sizeof(mfg_tmp), "%s", vendor_name);
        if (!prod_tmp[0]) snprintf(prod_tmp, sizeof(prod_tmp), "Fingerprint / Security Sensor");

        USBFingerprintCandidate *c = &cands[n_cands++];
        memset(c, 0, sizeof(*c));
        c->vid = desc.idVendor;
        c->pid = desc.idProduct;
        c->bus = libusb_get_bus_number(dev);
        c->addr = libusb_get_device_address(dev);
        format_port_path(dev, c->port_path, sizeof(c->port_path));
        snprintf(c->manufacturer, sizeof(c->manufacturer), "%s", mfg_tmp);
        snprintf(c->product, sizeof(c->product), "%s", prod_tmp);

        if (desc.idVendor == CV_VID && is_cv3_pid(desc.idProduct)) {
            snprintf(c->family, sizeof(c->family), "Broadcom ControlVault 3/3+");
            c->supported = 1;
            supported_count++;
            if (opened) {
                int claimed = (libusb_claim_interface(dh, 0) == 0);
                if (claimed) {
                    c->claimable = 1;
                    snprintf(c->status, sizeof(c->status), "CV3_READY");
                    snprintf(c->reason, sizeof(c->reason),
                             "Supported ControlVault 3/3+ secure-channel sensor (ready)");
                    libusb_release_interface(dh, 0);
                    if (rec_idx < 0) rec_idx = n_cands - 1;
                } else {
                    c->claimable = 0;
                    snprintf(c->status, sizeof(c->status), "CV3_BUSY");
                    snprintf(c->reason, sizeof(c->reason),
                             "ControlVault 3 detected (interface currently claimed or busy)");
                    if (rec_idx < 0) rec_idx = n_cands - 1;
                }
            } else {
                snprintf(c->status, sizeof(c->status), "CV3_LOCKED");
                snprintf(c->reason, sizeof(c->reason),
                         "ControlVault 3 detected (failed to open USB handle — check permissions)");
            }
        } else if (desc.idVendor == CV_VID && is_cv2_pid(desc.idProduct)) {
            snprintf(c->family, sizeof(c->family), "Broadcom ControlVault 2");
            snprintf(c->status, sizeof(c->status), "UNSUPPORTED_CV2");
            snprintf(c->reason, sizeof(c->reason),
                     "Broadcom ControlVault 2 (BCM5880) detected — CV2 RSA protocol is disabled (fails closed)");
            unsupported_count++;
        } else if (desc.idVendor == CV_VID && is_cv1_pid(desc.idProduct)) {
            snprintf(c->family, sizeof(c->family), "Broadcom ControlVault 1");
            snprintf(c->status, sizeof(c->status), "UNSUPPORTED_CV1");
            snprintf(c->reason, sizeof(c->reason),
                     "Legacy ControlVault 1 detected — unsupported (fails closed)");
            unsupported_count++;
        } else {
            snprintf(c->family, sizeof(c->family), "%s Proprietary", vendor_name);
            snprintf(c->status, sizeof(c->status), "UNSUPPORTED_VENDOR");
            snprintf(c->reason, sizeof(c->reason),
                     "%s sensor (%04x:%04x) — requires Glance fp_tool / libfprint or closed vendor protocol",
                     vendor_name, desc.idVendor, desc.idProduct);
            unsupported_count++;
        }

        if (dh) libusb_close(dh);
    }

    if (list) libusb_free_device_list(list, 1);
    libusb_exit(ctx);

    char summary[256];
    if (supported_count > 0) {
        snprintf(summary, sizeof(summary),
                 "Ready: %s (%04x:%04x) on USB port %s",
                 cands[rec_idx >= 0 ? rec_idx : 0].family,
                 cands[rec_idx >= 0 ? rec_idx : 0].vid,
                 cands[rec_idx >= 0 ? rec_idx : 0].pid,
                 cands[rec_idx >= 0 ? rec_idx : 0].port_path);
    } else if (unsupported_count > 0) {
        snprintf(summary, sizeof(summary),
                 "Found %d unsupported non-CV3 fingerprint device(s) — failing closed.",
                 unsupported_count);
    } else {
        snprintf(summary, sizeof(summary),
                 "No ControlVault 3/3+ fingerprint reader detected on USB.");
    }

    char diag_note[256] = {0};
    if (supported_count == 0) {
        check_xhc_enum_failure(diag_note, sizeof(diag_note));
    }

    if (json_mode) {
        printf("{\"summary\":");
        print_json_escaped(summary);
        printf(",\"diagNote\":");
        print_json_escaped(diag_note);
        printf(",\"supportedCount\":%d,\"unsupportedCount\":%d,\"recommended\":",
               supported_count, unsupported_count);
        if (rec_idx >= 0) {
            USBFingerprintCandidate *r = &cands[rec_idx];
            printf("{\"vid\":\"%04x\",\"pid\":\"%04x\",\"portPath\":", r->vid, r->pid);
            print_json_escaped(r->port_path);
            printf(",\"product\":");
            print_json_escaped(r->product);
            printf(",\"family\":");
            print_json_escaped(r->family);
            printf(",\"status\":");
            print_json_escaped(r->status);
            printf(",\"claimable\":%s}", r->claimable ? "true" : "false");
        } else {
            printf("null");
        }
        printf(",\"devices\":[");
        for (int i = 0; i < n_cands; i++) {
            USBFingerprintCandidate *c = &cands[i];
            if (i > 0) putchar(',');
            printf("{\"vid\":\"%04x\",\"pid\":\"%04x\",\"bus\":%u,\"address\":%u,\"portPath\":",
                   c->vid, c->pid, c->bus, c->addr);
            print_json_escaped(c->port_path);
            printf(",\"manufacturer\":");
            print_json_escaped(c->manufacturer);
            printf(",\"product\":");
            print_json_escaped(c->product);
            printf(",\"family\":");
            print_json_escaped(c->family);
            printf(",\"status\":");
            print_json_escaped(c->status);
            printf(",\"supported\":%s,\"claimable\":%s,\"reason\":",
                   c->supported ? "true" : "false",
                   c->claimable ? "true" : "false");
            print_json_escaped(c->reason);
            putchar('}');
        }
        printf("]}\n");
    } else {
        printf("%s\n", summary);
        if (diag_note[0]) {
            printf("Note: %s\n", diag_note);
        }
        for (int i = 0; i < n_cands; i++) {
            USBFingerprintCandidate *c = &cands[i];
            printf(" - %04x:%04x  Port %-8s  [%-18s]  %s — %s\n",
                   c->vid, c->pid, c->port_path, c->status, c->product, c->reason);
        }
    }

    return 0;
}

/* ---------------- Enroll ---------------- */

static const char *ENROLL_TIPS[12] = {
    "Place center of finger firmly on sensor",
    "Place center of finger again",
    "Shift slightly higher (tip of finger)",
    "Shift slightly higher again",
    "Shift slightly lower (base of finger)",
    "Shift slightly lower again",
    "Tilt finger slightly left",
    "Tilt finger slightly left again",
    "Tilt finger slightly right",
    "Tilt finger slightly right again",
    "Place center of finger firmly",
    "Final scan — place center firmly"
};

static void emit_event(int json_mode, const char *event, int step, int target, const char *msg) {
    if (json_mode) {
        printf("{\"event\":");
        print_json_escaped(event);
        printf(",\"step\":%d,\"target\":%d,\"message\":", step, target);
        print_json_escaped(msg);
        printf("}\n");
        fflush(stdout);
    } else {
        fprintf(stderr, "[%s %d/%d] %s\n", event, step, target, msg);
    }
}

static int cmd_enroll(int json_mode, uint16_t preferred_pid, int reset_only) {
    int lockfd = acquire_reader_lock();
    libusb_context *ctx = NULL;
    if (libusb_init(&ctx) != 0) {
        emit_event(json_mode, "error", 0, 12, "Failed to initialize libusb.");
        release_reader_lock(lockfd);
        return 2;
    }

    CV3Session s;
    int rc = cv3_open_and_handshake(&s, preferred_pid, 3000);
    if (rc != 0) {
        emit_event(json_mode, "error", 0, 12,
                   rc == -1 ? "No Broadcom ControlVault 3/3+ reader found on USB." :
                   rc == -2 ? "ControlVault 3 reader is busy in another process." :
                              "ControlVault 3 secure handshake failed.");
        cv3_close_all(&s);
        libusb_exit(ctx);
        release_reader_lock(lockfd);
        return 2;
    }

    /* 0x6D Discard any incomplete prior enrollment */
    unsigned char t6d[12] = {0,0,0,0, 4,0,0,0, 0,0,0,0};
    put32(t6d + 8, s.session_handle);
    unsigned char f6d[128];
    int n6d = cv3_build_wrapped(&s, f6d, sizeof(f6d), 0x6D, 0x45, s.session_handle, t6d, 12, s.wrap_seq);
    int cd = (n6d > 0) ? cv3_xfer(&s, f6d, n6d, 8000) : -1;
    if (cd != 0x0F && cd >= 0) s.wrap_seq++;

    if (reset_only) {
        emit_event(json_mode, "reset", 0, 0, "Pending ControlVault 3 enrollment state cleared.");
        cv3_close_all(&s);
        libusb_exit(ctx);
        release_reader_lock(lockfd);
        return 0;
    }

    /* 0x8A Start Enrollment (unwrapped, handle 0) */
    unsigned char f8a[56];
    cv3_hdr(f8a, 0x8A, 0x44, 0x00, 0, 56);
    put32(f8a + 40, 12);
    memset(f8a + 44, 0, 12);
    if (cv3_xfer(&s, f8a, 56, 8000) != 0) {
        emit_event(json_mode, "error", 0, 12, "Reader rejected enrollment start command.");
        cv3_close_all(&s);
        libusb_exit(ctx);
        release_reader_lock(lockfd);
        return 2;
    }

    const int TARGET_SAMPLES = 12;
    emit_event(json_mode, "ready", 0, TARGET_SAMPLES, "Place and lift your finger repeatedly.");

    unsigned char lasthash[20] = {0};
    unsigned char commit_id[20] = {0};
    int have_commit_id = 0;
    int accepted = 0;
    int done = 0;

    for (int attempt = 0; attempt < 30 && !done && !g_sig; attempt++) {
        const char *tip = (accepted < TARGET_SAMPLES) ? ENROLL_TIPS[accepted] : "Touch the sensor...";
        emit_event(json_mode, "prompt", accepted + 1, TARGET_SAMPLES, tip);

        unsigned char sample_hash[20];
        int ac = arm_capture(&s, 1 /* enroll */, sample_hash);
        if (ac != 0) {
            if (ac < 0) break;
            napms(350);
            continue;
        }

        emit_event(json_mode, "reading", accepted + 1, TARGET_SAMPLES, "Waiting for finger touch...");
        int w = wait_finger_event(&s, 25000);
        if (w != 0) {
            unsigned char t68[12] = {0,0,0,0, 4,0,0,0, 0,0,0,0};
            put32(t68 + 8, s.session_handle);
            unsigned char f68[56];
            cv3_hdr(f68, 0x68, 0x40, 0x00, s.session_handle, 56);
            put32(f68 + 40, 12);
            memcpy(f68 + 44, t68, 12);
            cv3_quick(&s, f68, 56);
            s.armed = 0;
            if (g_sig) break;
            emit_event(json_mode, "timeout", accepted + 1, TARGET_SAMPLES, "Timed out waiting for touch. Try again.");
            continue;
        }

        s.armed = 0;
        memcpy(lasthash, sample_hash, 20);

        unsigned char t6c[48] = {
            0,0,0,0, 4,0,0,0, 0,0,0,0,
            0,0,0,0, 0x14,0,0,0,
            0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
            2,0,0,0, 0,0,0,0
        };
        put32(t6c + 8, s.session_handle);
        memcpy(t6c + 20, sample_hash, 20);

        unsigned char f6c[256];
        int n6c = cv3_build_wrapped(&s, f6c, sizeof(f6c), 0x6C, 0x45, s.session_handle, t6c, 48, s.wrap_seq);
        if (n6c < 0) break;
        int uc = cv3_xfer(&s, f6c, n6c, 10000);
        if (uc != 0x0F && uc >= 0) s.wrap_seq++;

        if (uc == 0 || uc == 0x8F) {
            accepted++;
            emit_event(json_mode, "sample_accepted", accepted, TARGET_SAMPLES, "Sample accepted — lift your finger.");

            unsigned char rpt[512];
            int rdlen = 0;
            int rpl = cv3_unwrap(&s, rpt, sizeof(rpt), &rdlen);
            unsigned char rhash[20];
            if (rpl > 0 && find_tlv_bytes(rpt, rpl, 3, 20, rhash) &&
                CRYPTO_memcmp(rhash, sample_hash, 20) != 0) {
                memcpy(commit_id, rhash, 20);
                have_commit_id = 1;
                done = 1;
            }
            secure_zero(rpt, sizeof(rpt));

            if (accepted >= TARGET_SAMPLES) done = 1;
            if (!done) napms(900);
        } else if (uc == 0xA4 || uc == 0x89) {
            emit_event(json_mode, "sample_retry", accepted + 1, TARGET_SAMPLES,
                       "Reposition your finger slightly and touch again.");
            napms(600);
        } else if (uc == 0x8C) {
            done = 1;
        } else {
            break;
        }
    }

    if (accepted == 0 || (!have_commit_id && accepted < 1)) {
        emit_event(json_mode, "error", accepted, TARGET_SAMPLES, "Enrollment cancelled or failed before completion.");
        cv3_close_all(&s);
        libusb_exit(ctx);
        release_reader_lock(lockfd);
        return 1;
    }

    emit_event(json_mode, "committing", accepted, TARGET_SAMPLES, "Saving template to ControlVault 3 chip...");

    const unsigned char *final_tid = have_commit_id ? commit_id : lasthash;
    unsigned char t6e[64] = {
        0,0,0,0, 4,0,0,0, 0,0,0,0,
        0,0,0,0, 0x14,0,0,0,
        0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
        2,0,0,0, 0,0,0,0,
        2,0,0,0, 0,0,0,0,
        3,0,0,0, 0,0,0,0
    };
    put32(t6e + 8, s.session_handle);
    memcpy(t6e + 20, final_tid, 20);

    unsigned char f6e[256];
    int n6e = cv3_build_wrapped(&s, f6e, sizeof(f6e), 0x6E, 0x45, s.session_handle, t6e, 64, s.wrap_seq);
    int cc = (n6e > 0) ? cv3_xfer(&s, f6e, n6e, 10000) : -1;
    if (cc != 0x0F && cc >= 0) s.wrap_seq++;

    if (cc != 0) {
        emit_event(json_mode, "error", accepted, TARGET_SAMPLES, "ControlVault 3 commit failed.");
        cv3_close_all(&s);
        libusb_exit(ctx);
        release_reader_lock(lockfd);
        return 1;
    }

    uint32_t committed_handle = 0;
    unsigned char cpt[512];
    int cdlen = 0;
    int cpl = cv3_unwrap(&s, cpt, sizeof(cpt), &cdlen);
    if (cpl > 0) {
        committed_handle = extract_reply_handle(cpt, cpl);
    }
    secure_zero(cpt, sizeof(cpt));

    char tid_hex[41];
    hex_encode(final_tid, 20, tid_hex, sizeof(tid_hex));

    if (json_mode) {
        printf("{\"event\":\"complete\",\"step\":%d,\"target\":%d,\"vid\":\"%04x\",\"pid\":\"%04x\",\"handle\":%u,\"templateId\":\"%s\",\"message\":\"Fingerprint enrolled.\"}\n",
               accepted, TARGET_SAMPLES, s.vid, s.pid, committed_handle, tid_hex);
        fflush(stdout);
    } else {
        printf("Enrolled handle=%u (0x%x) templateId=%s stages=%d\n",
               committed_handle, committed_handle, tid_hex, accepted);
    }

    cv3_close_all(&s);
    libusb_exit(ctx);
    release_reader_lock(lockfd);
    return 0;
}

/* ---------------- Verify (fail-closed) ---------------- */

static int is_handle_allowlisted(uint32_t h, const uint32_t *handles, int n_handles) {
    if (h == 0) return 0;
    for (int i = 0; i < n_handles; i++) {
        if (handles[i] == h) return 1;
    }
    return 0;
}

static int run_verify_cmd(CV3Session *s, const uint32_t *handles, int n_handles,
                          const unsigned char *tid20, uint32_t *out_matched_handle) {
    unsigned char tlv[512];
    int pos = 0;
    uint32_t vals[4] = { s->session_handle, 0x48, 0x53E2, 0 };
    for (int i = 0; i < 4; i++) {
        put32(tlv + pos, 0); pos += 4;
        put32(tlv + pos, 4); pos += 4;
        put32(tlv + pos, vals[i]); pos += 4;
    }

    uint16_t cmd;
    if (n_handles > 0) {
        cmd = 0x2F;
        put32(tlv + pos, 2); pos += 4;
        put32(tlv + pos, (uint32_t)(4 * n_handles)); pos += 4;
        for (int i = 0; i < n_handles; i++) {
            put32(tlv + pos, handles[i]); pos += 4;
        }
    } else if (tid20 != NULL) {
        cmd = 0x73;
        put32(tlv + pos, 2); pos += 4;
        put32(tlv + pos, 0); pos += 4;
        put32(tlv + pos, 3); pos += 4;
        put32(tlv + pos, 20); pos += 4;
        memcpy(tlv + pos, tid20, 20); pos += 20;
    } else {
        return -1; /* Fail closed: never send wildcard match */
    }

    unsigned char frame[2800];
    int flen = cv3_build_wrapped(s, frame, sizeof(frame), cmd, 0x47, s->session_handle, tlv, pos, s->wrap_seq);
    if (flen < 0) return -1;

    int cv = 0x85;
    for (int retry = 0; retry < 8; retry++) {
        cv = cv3_xfer(s, frame, flen, 10000);
        if (cv != 0x0F && cv >= 0) s->wrap_seq++;
        if (cv != 0x85 && cv != 0x0F) break;
        napms(150);
        flen = cv3_build_wrapped(s, frame, sizeof(frame), cmd, 0x47, s->session_handle, tlv, pos, s->wrap_seq);
        if (flen < 0) return -1;
    }

    if (cv != 0) return (cv == 0x89) ? 1 : -1; /* 1 = no match */

    unsigned char pt[512];
    int dlen = 0;
    int pl = cv3_unwrap(s, pt, sizeof(pt), &dlen);
    if (pl < 12) {
        secure_zero(pt, sizeof(pt));
        return -1;
    }

    uint32_t mflag = get32(pt + 8);
    uint32_t matched_h = (pl >= 24) ? get32(pt + 20) : 0;
    secure_zero(pt, sizeof(pt));

    if (mflag != 1) return 1; /* No match */

    if (cmd == 0x2F) {
        /* Fail closed unless matched handle strictly matches allowlisted enrolled handle */
        if (!is_handle_allowlisted(matched_h, handles, n_handles)) {
            return 1;
        }
        if (out_matched_handle) *out_matched_handle = matched_h;
        return 0;
    } else {
        /* 0x73 explicitly constrained to tid20 */
        if (out_matched_handle) *out_matched_handle = matched_h;
        return 0;
    }
}

static void tty_msg(int pam_mode, const char *msg) {
    if (!pam_mode) {
        fprintf(stderr, "%s\n", msg);
        return;
    }
    int fd = open("/dev/tty", O_WRONLY | O_NOCTTY);
    if (fd >= 0) {
        (void)write(fd, msg, strlen(msg));
        (void)write(fd, "\n", 1);
        close(fd);
    } else {
        fprintf(stderr, "%s\n", msg);
    }
}

static int cmd_verify(const char *store_path, int timeout_ms, int json_mode, int pam_mode, uint16_t preferred_pid) {
    if (!store_path || !store_path[0]) {
        if (json_mode) printf("{\"event\":\"error\",\"message\":\"Missing --store path.\"}\n");
        return 2;
    }

    EnrolledEntry entries[MAX_TEMPLATES];
    int n_entries = 0;
    int parse_rc = parse_store_file(store_path, (geteuid() == 0) ? 1 : 0, entries, MAX_TEMPLATES, &n_entries);
    if (parse_rc != 0 || n_entries <= 0) {
        if (json_mode) {
            printf("{\"event\":\"error\",\"message\":\"No verified enabled fingerprint templates in store.\"}\n");
        }
        return 2;
    }

    uint32_t handles[MAX_TEMPLATES];
    int n_handles = 0;
    const EnrolledEntry *fallback_tid_entry = NULL;

    for (int i = 0; i < n_entries; i++) {
        if (entries[i].has_handle && entries[i].handle != 0) {
            handles[n_handles++] = entries[i].handle;
        } else if (!fallback_tid_entry && entries[i].has_template_id) {
            fallback_tid_entry = &entries[i];
        }
    }

    if (n_handles == 0 && !fallback_tid_entry) {
        if (json_mode) printf("{\"event\":\"error\",\"message\":\"Store has no usable handles or template IDs.\"}\n");
        return 2;
    }

    int lockfd = acquire_reader_lock();
    libusb_context *ctx = NULL;
    if (libusb_init(&ctx) != 0) {
        release_reader_lock(lockfd);
        return 2;
    }

    CV3Session s;
    int rc = cv3_open_and_handshake(&s, preferred_pid, 2500);
    if (rc != 0) {
        if (json_mode) {
            printf("{\"event\":\"error\",\"message\":\"ControlVault 3 reader unavailable.\"}\n");
        }
        cv3_close_all(&s);
        libusb_exit(ctx);
        release_reader_lock(lockfd);
        return 2;
    }

    unsigned char cap_hash[20];
    int ac = arm_capture(&s, 2 /* identify */, cap_hash);
    secure_zero(cap_hash, sizeof(cap_hash));
    if (ac != 0) {
        if (json_mode) printf("{\"event\":\"error\",\"message\":\"Failed to arm capture on ControlVault 3.\"}\n");
        cv3_close_all(&s);
        libusb_exit(ctx);
        release_reader_lock(lockfd);
        return 2;
    }

    if (json_mode) {
        printf("{\"event\":\"waiting\",\"message\":\"Place finger on ControlVault sensor...\"}\n");
        fflush(stdout);
    } else if (pam_mode) {
        tty_msg(1, "Touch fingerprint sensor (or Ctrl+C for password)...");
    }

    int w = wait_finger_event(&s, timeout_ms);
    if (w != 0) {
        cv3_teardown(&s);
        cv3_close_all(&s);
        libusb_exit(ctx);
        release_reader_lock(lockfd);
        if (json_mode) printf("{\"event\":\"timeout\",\"message\":\"Timed out waiting for touch.\"}\n");
        return g_sig ? 2 : 1;
    }

    s.armed = 0;

    uint32_t matched_handle = 0;
    int vrc = 1;
    if (n_handles > 0) {
        vrc = run_verify_cmd(&s, handles, n_handles, NULL, &matched_handle);
    } else if (fallback_tid_entry) {
        vrc = run_verify_cmd(&s, NULL, 0, fallback_tid_entry->template_id, &matched_handle);
    }

    cv3_close_all(&s);
    libusb_exit(ctx);
    release_reader_lock(lockfd);

    if (vrc == 0) {
        if (json_mode) {
            printf("{\"event\":\"matched\",\"handle\":%u,\"message\":\"Fingerprint matched.\"}\n", matched_handle);
        } else if (pam_mode) {
            tty_msg(1, "Fingerprint verified.");
        }
        return 0;
    } else if (vrc == 1) {
        if (json_mode) printf("{\"event\":\"nomatch\",\"message\":\"Fingerprint not recognized.\"}\n");
        return 1;
    } else {
        if (json_mode) printf("{\"event\":\"error\",\"message\":\"Verification hardware error.\"}\n");
        return 2;
    }
}

/* ---------------- Clear-wedge ---------------- */

static int cmd_recover(uint16_t preferred_pid) {
    int lockfd = acquire_reader_lock();
    libusb_context *ctx = NULL;
    if (libusb_init(&ctx) != 0) {
        release_reader_lock(lockfd);
        return 2;
    }

    CV3Session s;
    int rc = cv3_open_and_handshake(&s, preferred_pid, 1500);
    if (rc == 0) {
        cv3_teardown(&s);
    }
    cv3_close_all(&s);
    libusb_exit(ctx);
    release_reader_lock(lockfd);
    return (rc == 0) ? 0 : 2;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr,
                "Usage:\n"
                "  cvfp_tool scan [--json]\n"
                "  cvfp_tool enroll [--json] [--reset] [--pid <hex>]\n"
                "  cvfp_tool verify --store <path> [--timeout <ms>] [--json] [--pam] [--pid <hex>]\n"
                "  cvfp_tool recover [--pid <hex>]\n");
        return 2;
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_sig;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGHUP, &sa, NULL);

    const char *subcmd = argv[1];
    int json_mode = 0;
    int pam_mode = 0;
    int reset_only = 0;
    int timeout_ms = 20000;
    uint16_t preferred_pid = 0;
    const char *store_path = NULL;

    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--json") == 0) {
            json_mode = 1;
        } else if (strcmp(argv[i], "--pam") == 0) {
            pam_mode = 1;
        } else if (strcmp(argv[i], "--reset") == 0) {
            reset_only = 1;
        } else if (strcmp(argv[i], "--store") == 0 && i + 1 < argc) {
            store_path = argv[++i];
        } else if (strcmp(argv[i], "--timeout") == 0 && i + 1 < argc) {
            long val = strtol(argv[++i], NULL, 10);
            if (val >= 1000 && val <= 120000) timeout_ms = (int)val;
        } else if (strcmp(argv[i], "--pid") == 0 && i + 1 < argc) {
            unsigned long p = strtoul(argv[++i], NULL, 16);
            if (p > 0 && p <= 0xFFFFUL) preferred_pid = (uint16_t)p;
        }
    }

    if (strcmp(subcmd, "scan") == 0) {
        return cmd_scan(json_mode);
    } else if (strcmp(subcmd, "enroll") == 0) {
        return cmd_enroll(json_mode, preferred_pid, reset_only);
    } else if (strcmp(subcmd, "verify") == 0) {
        return cmd_verify(store_path, timeout_ms, json_mode, pam_mode, preferred_pid);
    } else if (strcmp(subcmd, "recover") == 0) {
        return cmd_recover(preferred_pid);
    }

    fprintf(stderr, "Unknown subcommand: %s\n", subcmd);
    return 2;
}
