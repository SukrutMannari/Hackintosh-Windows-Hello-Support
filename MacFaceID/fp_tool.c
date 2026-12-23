/*
 * fp_tool.c — Hardened multi-vendor USB fingerprint backend for Glance
 *
 * Uses upstream libfprint (LGPL-2.1+) dynamically via @rpath/libfprint-2.2.dylib
 * so ~266 USB fingerprint sensors across Synaptics, Goodix MOC, ELAN, EgisTec,
 * FPC, FocalTech, Realtek, Microarray, UPEK, AuthenTec, Validity, DigitalPersona,
 * NextBiometrics, SecuGen, and Veridicom work on macOS with zero kernel kexts.
 *
 * Security invariants:
 * - Fail-closed allowlist store (regular file, O_NOFOLLOW, 0600 in 0700 dir).
 * - Under --root-only (PAM sudo mode), rejects stores/dirs not owned by uid 0.
 * - Deserialized FpPrint records are bound strictly to target username, driver,
 *   deviceId, and enabled=true before hardware verify/identify is ever invoked.
 * - Zero wildcard fallback; empty/tampered store rejects before opening USB.
 * - Clean pthread-backed timeout/signal cancellation & explicit fp_device_close_sync.
 */

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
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

#include <gusb.h>
#include <libfprint-2/fprint.h>

#include "glance_fp_ext.h"

#define MAX_PROFILES       32
/* SIGFM templates (Betterlife 347d:0304) are much larger than NBIS ones. */
#define MAX_STORE_BYTES    (32 * 1024 * 1024)
#define MAX_BLOB_BYTES     (1024 * 1024)

typedef struct {
    char id[64];
    char name[128];
    char finger[64];
    char driver[64];
    char device_id[128];
    char username[64];
    char print_b64[MAX_BLOB_BYTES];
    int enabled;
    long long created_at;
} StoredProfile;

typedef struct {
    StoredProfile items[MAX_PROFILES];
    int count;
} ProfileStore;

typedef struct {
    pthread_mutex_t mu;
    GCancellable *cancellable;
    int timeout_seconds;
    int stop;
    int timed_out;
    int signalled;
    pthread_t thread;
    int thread_started;
} Watchdog;

static volatile sig_atomic_t g_signal_seen = 0;

static void on_sig(int sig) {
    (void)sig;
    g_signal_seen = 1;
}

static void *watchdog_thread(void *arg) {
    Watchdog *w = (Watchdog *)arg;
    struct timespec start, now;
    clock_gettime(CLOCK_MONOTONIC, &start);
    for (;;) {
        usleep(50000);
        pthread_mutex_lock(&w->mu);
        int should_stop = w->stop;
        pthread_mutex_unlock(&w->mu);
        if (should_stop) break;

        if (g_signal_seen) {
            pthread_mutex_lock(&w->mu);
            w->signalled = 1;
            GCancellable *c = w->cancellable;
            pthread_mutex_unlock(&w->mu);
            if (c) g_cancellable_cancel(c);
            break;
        }
        if (w->timeout_seconds > 0) {
            clock_gettime(CLOCK_MONOTONIC, &now);
            long elapsed = (long)(now.tv_sec - start.tv_sec);
            if (elapsed >= w->timeout_seconds) {
                pthread_mutex_lock(&w->mu);
                w->timed_out = 1;
                GCancellable *c = w->cancellable;
                pthread_mutex_unlock(&w->mu);
                if (c) g_cancellable_cancel(c);
                break;
            }
        }
    }
    return NULL;
}

static void watchdog_start(Watchdog *w, GCancellable *c, int timeout_seconds) {
    memset(w, 0, sizeof(*w));
    pthread_mutex_init(&w->mu, NULL);
    w->cancellable = c;
    w->timeout_seconds = timeout_seconds;
    g_signal_seen = 0;
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_sig;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);
    if (pthread_create(&w->thread, NULL, watchdog_thread, w) == 0) {
        w->thread_started = 1;
    }
}

static void watchdog_stop(Watchdog *w) {
    if (!w) return;
    if (w->thread_started) {
        pthread_mutex_lock(&w->mu);
        w->stop = 1;
        pthread_mutex_unlock(&w->mu);
        pthread_join(w->thread, NULL);
        w->thread_started = 0;
    }
    pthread_mutex_destroy(&w->mu);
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

static void emit_error(int json_mode, const char *msg) {
    if (json_mode) {
        printf("{\"event\":\"error\",\"message\":");
        print_json_escaped(msg ? msg : "Unknown error");
        printf("}\n");
    } else {
        fprintf(stderr, "fp_tool error: %s\n", msg ? msg : "Unknown error");
    }
}

static int valid_username(const char *u) {
    if (!u || !u[0]) return 0;
    size_t n = strlen(u);
    if (n > 64) return 0;
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)u[i];
        if (!(isalnum(c) || c == '.' || c == '_' || c == '-')) return 0;
    }
    return 1;
}

static void sanitize_label(const char *in, char *out, size_t out_sz, const char *fallback) {
    size_t j = 0;
    if (in) {
        for (size_t i = 0; in[i] && j + 1 < out_sz; i++) {
            unsigned char c = (unsigned char)in[i];
            if (c >= 0x20 && c != 0x7f) out[j++] = (char)c;
        }
    }
    out[j] = '\0';
    if (j == 0 && fallback) {
        snprintf(out, out_sz, "%s", fallback);
    }
}

static int valid_id(const char *s) {
    if (!s || !s[0]) return 0;
    size_t n = strlen(s);
    if (n > 63) return 0;
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)s[i];
        if (!(isalnum(c) || c == '-' || c == '_')) return 0;
    }
    return 1;
}

/* Pure C Base64 encoder/decoder (RFC 4648) */
static int b64_encode(const unsigned char *in, size_t in_len, char *out, size_t out_sz) {
    static const char tbl[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    size_t needed = ((in_len + 2) / 3) * 4 + 1;
    if (!out || out_sz < needed) return -1;
    size_t o = 0;
    for (size_t i = 0; i < in_len; i += 3) {
        uint32_t v = (uint32_t)in[i] << 16;
        if (i + 1 < in_len) v |= (uint32_t)in[i + 1] << 8;
        if (i + 2 < in_len) v |= (uint32_t)in[i + 2];
        out[o++] = tbl[(v >> 18) & 0x3F];
        out[o++] = tbl[(v >> 12) & 0x3F];
        out[o++] = (i + 1 < in_len) ? tbl[(v >> 6) & 0x3F] : '=';
        out[o++] = (i + 2 < in_len) ? tbl[v & 0x3F] : '=';
    }
    out[o] = '\0';
    return 0;
}

static int b64_val(unsigned char c) {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return -1;
}

static int b64_decode(const char *in, unsigned char *out, size_t out_cap, size_t *out_len) {
    if (!in || !out || !out_len) return -1;
    size_t len = strlen(in);
    if (len == 0 || (len % 4) != 0) return -1;
    size_t o = 0;
    for (size_t i = 0; i < len; i += 4) {
        int a = b64_val((unsigned char)in[i]);
        int b = b64_val((unsigned char)in[i + 1]);
        int pad1 = (in[i + 2] == '=');
        int pad2 = (in[i + 3] == '=');
        int c = pad1 ? 0 : b64_val((unsigned char)in[i + 2]);
        int d = pad2 ? 0 : b64_val((unsigned char)in[i + 3]);
        if (a < 0 || b < 0 || c < 0 || d < 0) return -1;
        if (pad1 && !pad2) return -1;
        if ((pad1 || pad2) && (i + 4 < len)) return -1;
        uint32_t v = ((uint32_t)a << 18) | ((uint32_t)b << 12) | ((uint32_t)c << 6) | (uint32_t)d;
        if (o >= out_cap) return -1;
        out[o++] = (unsigned char)((v >> 16) & 0xFF);
        if (!pad1) {
            if (o >= out_cap) return -1;
            out[o++] = (unsigned char)((v >> 8) & 0xFF);
        }
        if (!pad2) {
            if (o >= out_cap) return -1;
            out[o++] = (unsigned char)(v & 0xFF);
        }
    }
    *out_len = o;
    return 0;
}

static FpFinger parse_finger(const char *s) {
    if (!s) return FP_FINGER_RIGHT_INDEX;
    if (strcmp(s, "left-thumb") == 0) return FP_FINGER_LEFT_THUMB;
    if (strcmp(s, "left-index-finger") == 0) return FP_FINGER_LEFT_INDEX;
    if (strcmp(s, "left-middle-finger") == 0) return FP_FINGER_LEFT_MIDDLE;
    if (strcmp(s, "left-ring-finger") == 0) return FP_FINGER_LEFT_RING;
    if (strcmp(s, "left-little-finger") == 0) return FP_FINGER_LEFT_LITTLE;
    if (strcmp(s, "right-thumb") == 0) return FP_FINGER_RIGHT_THUMB;
    if (strcmp(s, "right-index-finger") == 0) return FP_FINGER_RIGHT_INDEX;
    if (strcmp(s, "right-middle-finger") == 0) return FP_FINGER_RIGHT_MIDDLE;
    if (strcmp(s, "right-ring-finger") == 0) return FP_FINGER_RIGHT_RING;
    if (strcmp(s, "right-little-finger") == 0) return FP_FINGER_RIGHT_LITTLE;
    return FP_FINGER_RIGHT_INDEX;
}

static int resolve_default_store_path(const char *username, int root_only, char *out, size_t out_sz) {
    if (!valid_username(username)) return -1;
    if (root_only) {
        snprintf(out, out_sz, "/Library/Application Support/Glance/pam_fp/fprint/%s.json", username);
        return 0;
    }
    struct passwd *pw = getpwnam(username);
    const char *home = (pw && pw->pw_dir && pw->pw_dir[0]) ? pw->pw_dir : getenv("HOME");
    if (!home || !home[0]) return -1;
    snprintf(out, out_sz, "%s/Library/Application Support/Glance/fingerprints/fprint/%s.json", home, username);
    return 0;
}

static int acquire_fp_lock(const char *username) {
    char lock_path[PATH_MAX];
    if (geteuid() == 0) {
        snprintf(lock_path, sizeof(lock_path), "/var/run/glance-fp.lock");
    } else {
        struct passwd *pw = getpwnam(username);
        const char *home = (pw && pw->pw_dir) ? pw->pw_dir : getenv("HOME");
        if (!home) return -1;
        char dir[PATH_MAX];
        snprintf(dir, sizeof(dir), "%s/Library/Application Support/Glance", home);
        mkdir(dir, 0700);
        snprintf(lock_path, sizeof(lock_path), "%s/fp.lock", dir);
    }
    int fd = open(lock_path, O_CREAT | O_RDWR | O_NOFOLLOW, 0600);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        close(fd);
        return -1;
    }
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        close(fd);
        return -2;
    }
    return fd;
}

static void release_fp_lock(int fd) {
    if (fd >= 0) {
        flock(fd, LOCK_UN);
        close(fd);
    }
}

/* Hardened store I/O & string-aware JSON parser */
static int ensure_secure_dir_chain(const char *file_path) {
    char dir[PATH_MAX];
    snprintf(dir, sizeof(dir), "%s", file_path);
    char *slash = strrchr(dir, '/');
    if (!slash) return -1;
    *slash = '\0';

    struct stat lst;
    if (lstat(dir, &lst) == 0) {
        if (S_ISLNK(lst.st_mode) || !S_ISDIR(lst.st_mode)) return -1;
        chmod(dir, 0700);
        return 0;
    }

    char cur[PATH_MAX] = "";
    char *p = dir;
    if (*p == '/') {
        strlcpy(cur, "/", sizeof(cur));
        p++;
    }
    while (*p) {
        char *next = strchr(p, '/');
        if (next) *next = '\0';
        if (strlen(cur) > 1) strlcat(cur, "/", sizeof(cur));
        strlcat(cur, p, sizeof(cur));
        struct stat st;
        if (stat(cur, &st) != 0) {
            if (mkdir(cur, 0700) != 0 && errno != EEXIST) return -1;
        } else if (!S_ISDIR(st.st_mode)) {
            return -1;
        }
        if (!next) break;
        p = next + 1;
    }
    if (lstat(dir, &lst) != 0 || S_ISLNK(lst.st_mode) || !S_ISDIR(lst.st_mode)) return -1;
    chmod(dir, 0700);
    return 0;
}

static int validate_store_security(const char *path, int root_only, int allow_missing) {
    char dir[PATH_MAX];
    snprintf(dir, sizeof(dir), "%s", path);
    char *slash = strrchr(dir, '/');
    if (!slash) return -1;
    *slash = '\0';

    struct stat dst;
    if (lstat(dir, &dst) != 0) {
        if (allow_missing && !root_only && errno == ENOENT) return 1;
        return -1;
    }
    if (S_ISLNK(dst.st_mode) || !S_ISDIR(dst.st_mode)) return -1;
    if (root_only) {
        if (dst.st_uid != 0 || (dst.st_mode & 077) != 0) return -1;
    } else if (geteuid() != 0) {
        if (dst.st_uid != getuid() || (dst.st_mode & 077) != 0) return -1;
    }

    struct stat fst;
    if (lstat(path, &fst) != 0) {
        if (allow_missing && errno == ENOENT) return 1;
        return -1;
    }
    if (S_ISLNK(fst.st_mode) || !S_ISREG(fst.st_mode)) return -1;
    if ((fst.st_mode & 077) != 0) return -1;
    if (root_only) {
        if (fst.st_uid != 0) return -1;
    } else if (geteuid() != 0) {
        if (fst.st_uid != getuid()) return -1;
    }
    return 0;
}

static const char *skip_ws(const char *p) {
    while (*p && (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')) p++;
    return p;
}

static const char *parse_json_string(const char *p, char *out, size_t out_sz) {
    if (*p != '"') return NULL;
    p++;
    size_t j = 0;
    while (*p && *p != '"') {
        unsigned char c = (unsigned char)*p;
        if (c == '\\') {
            p++;
            if (!*p) return NULL;
            char esc = *p;
            if (esc == 'n') c = '\n';
            else if (esc == 'r') c = '\r';
            else if (esc == 't') c = '\t';
            else c = (unsigned char)esc;
        }
        if (out && j + 1 < out_sz) out[j++] = (char)c;
        p++;
    }
    if (*p != '"') return NULL;
    if (out) out[j] = '\0';
    return p + 1;
}

static const char *skip_json_value(const char *p) {
    p = skip_ws(p);
    if (*p == '"') {
        return parse_json_string(p, NULL, 0);
    } else if (*p == '{' || *p == '[') {
        char open_c = *p;
        char close_c = (open_c == '{') ? '}' : ']';
        int depth = 1;
        p++;
        while (*p && depth > 0) {
            if (*p == '"') {
                p = parse_json_string(p, NULL, 0);
                if (!p) return NULL;
                continue;
            }
            if (*p == open_c) depth++;
            else if (*p == close_c) depth--;
            p++;
        }
        return (depth == 0) ? p : NULL;
    } else {
        while (*p && *p != ',' && *p != '}' && *p != ']' && !isspace((unsigned char)*p)) p++;
        return p;
    }
}

static int parse_profile_obj(const char *obj, size_t obj_len, StoredProfile *out) {
    memset(out, 0, sizeof(*out));
    out->enabled = 1;
    char *copy = (char *)malloc(obj_len + 1);
    if (!copy) return -1;
    memcpy(copy, obj, obj_len);
    copy[obj_len] = '\0';

    const char *p = skip_ws(copy);
    if (*p != '{') { free(copy); return -1; }
    p = skip_ws(p + 1);

    while (*p && *p != '}') {
        char key[64];
        p = parse_json_string(p, key, sizeof(key));
        if (!p) { free(copy); return -1; }
        p = skip_ws(p);
        if (*p != ':') { free(copy); return -1; }
        p = skip_ws(p + 1);

        if (strcmp(key, "id") == 0) {
            p = parse_json_string(p, out->id, sizeof(out->id));
        } else if (strcmp(key, "name") == 0) {
            p = parse_json_string(p, out->name, sizeof(out->name));
        } else if (strcmp(key, "finger") == 0) {
            p = parse_json_string(p, out->finger, sizeof(out->finger));
        } else if (strcmp(key, "driver") == 0) {
            p = parse_json_string(p, out->driver, sizeof(out->driver));
        } else if (strcmp(key, "deviceId") == 0) {
            p = parse_json_string(p, out->device_id, sizeof(out->device_id));
        } else if (strcmp(key, "username") == 0) {
            p = parse_json_string(p, out->username, sizeof(out->username));
        } else if (strcmp(key, "printB64") == 0) {
            p = parse_json_string(p, out->print_b64, sizeof(out->print_b64));
        } else if (strcmp(key, "enabled") == 0) {
            if (strncmp(p, "true", 4) == 0) { out->enabled = 1; p += 4; }
            else if (strncmp(p, "false", 5) == 0) { out->enabled = 0; p += 5; }
            else p = NULL;
        } else if (strcmp(key, "createdAt") == 0) {
            char *endp = NULL;
            out->created_at = strtoll(p, &endp, 10);
            p = endp;
        } else {
            p = skip_json_value(p);
        }
        if (!p) { free(copy); return -1; }
        p = skip_ws(p);
        if (*p == ',') p = skip_ws(p + 1);
        else if (*p != '}') { free(copy); return -1; }
    }
    free(copy);

    if (!valid_id(out->id) || !out->driver[0] || !out->device_id[0] ||
        !valid_username(out->username) || !out->print_b64[0]) {
        return -1;
    }
    return 0;
}

static int load_store(const char *path, int root_only, int allow_missing, ProfileStore *store, char *err_msg, size_t err_sz) {
    memset(store, 0, sizeof(*store));
    int vrc = validate_store_security(path, root_only, allow_missing);
    if (vrc < 0) {
        snprintf(err_msg, err_sz, "Insecure or missing fingerprint store (%s).", path);
        return -1;
    }
    if (vrc == 1) return 0;

    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) {
        snprintf(err_msg, err_sz, "Failed to open fingerprint store.");
        return -1;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0 || st.st_size > MAX_STORE_BYTES) {
        close(fd);
        snprintf(err_msg, err_sz, "Invalid fingerprint store size or type.");
        return -1;
    }
    char *buf = (char *)malloc((size_t)st.st_size + 1);
    if (!buf) { close(fd); return -1; }
    ssize_t n = read(fd, buf, (size_t)st.st_size);
    close(fd);
    if (n != st.st_size) {
        free(buf);
        snprintf(err_msg, err_sz, "Short read on fingerprint store.");
        return -1;
    }
    buf[n] = '\0';

    const char *p = skip_ws(buf);
    if (*p != '{') { free(buf); snprintf(err_msg, err_sz, "Malformed JSON store."); return -1; }
    p = skip_ws(p + 1);
    while (*p && *p != '}') {
        char key[64];
        p = parse_json_string(p, key, sizeof(key));
        if (!p) { free(buf); snprintf(err_msg, err_sz, "Malformed JSON key."); return -1; }
        p = skip_ws(p);
        if (*p != ':') { free(buf); snprintf(err_msg, err_sz, "Malformed JSON colon."); return -1; }
        p = skip_ws(p + 1);

        if (strcmp(key, "profiles") == 0) {
            if (*p != '[') { free(buf); snprintf(err_msg, err_sz, "Expected profiles array."); return -1; }
            p = skip_ws(p + 1);
            while (*p && *p != ']') {
                const char *obj_start = p;
                const char *obj_end = skip_json_value(p);
                if (!obj_end || *obj_start != '{') {
                    free(buf);
                    snprintf(err_msg, err_sz, "Malformed profile object in store.");
                    return -1;
                }
                if (store->count < MAX_PROFILES) {
                    static StoredProfile prof; /* too large for the stack */
                    if (parse_profile_obj(obj_start, (size_t)(obj_end - obj_start), &prof) == 0) {
                        store->items[store->count++] = prof;
                    }
                }
                p = skip_ws(obj_end);
                if (*p == ',') p = skip_ws(p + 1);
                else if (*p != ']') { free(buf); snprintf(err_msg, err_sz, "Malformed profiles array separator."); return -1; }
            }
            if (*p == ']') p++;
        } else {
            p = skip_json_value(p);
        }
        if (!p) { free(buf); snprintf(err_msg, err_sz, "Malformed JSON value."); return -1; }
        p = skip_ws(p);
        if (*p == ',') p = skip_ws(p + 1);
        else if (*p != '}') break;
    }

    free(buf);
    return 0;
}

static void fprint_json_escaped(FILE *fp, const char *s) {
    fputc('"', fp);
    if (s) {
        for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
            unsigned char c = *p;
            if (c == '"' || c == '\\') fprintf(fp, "\\%c", c);
            else if (c == '\n') fputs("\\n", fp);
            else if (c == '\r') fputs("\\r", fp);
            else if (c == '\t') fputs("\\t", fp);
            else if (c < 0x20) fprintf(fp, "\\u%04x", c);
            else fputc(c, fp);
        }
    }
    fputc('"', fp);
}

static int save_store(const char *path, const ProfileStore *store, char *err_msg, size_t err_sz) {
    if (ensure_secure_dir_chain(path) != 0) {
        snprintf(err_msg, err_sz, "Failed creating 0700 store directory.");
        return -1;
    }
    struct stat existing;
    if (lstat(path, &existing) == 0) {
        if (S_ISLNK(existing.st_mode) || !S_ISREG(existing.st_mode)) {
            snprintf(err_msg, err_sz, "Refusing to overwrite symlink/non-regular store.");
            return -1;
        }
    }
    char tmp_path[PATH_MAX];
    snprintf(tmp_path, sizeof(tmp_path), "%s.tmp.%d.%ld", path, (int)getpid(), (long)time(NULL));
    int fd = open(tmp_path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (fd < 0) {
        snprintf(err_msg, err_sz, "Failed creating temporary 0600 store file.");
        return -1;
    }
    FILE *fp = fdopen(fd, "w");
    if (!fp) {
        close(fd);
        unlink(tmp_path);
        return -1;
    }
    fprintf(fp, "{\n  \"version\": 1,\n  \"backend\": \"libfprint\",\n  \"profiles\": [\n");
    for (int i = 0; i < store->count; i++) {
        const StoredProfile *pr = &store->items[i];
        fprintf(fp, "    {\n");
        fprintf(fp, "      \"id\": "); fprint_json_escaped(fp, pr->id); fprintf(fp, ",\n");
        fprintf(fp, "      \"name\": "); fprint_json_escaped(fp, pr->name); fprintf(fp, ",\n");
        fprintf(fp, "      \"finger\": "); fprint_json_escaped(fp, pr->finger); fprintf(fp, ",\n");
        fprintf(fp, "      \"driver\": "); fprint_json_escaped(fp, pr->driver); fprintf(fp, ",\n");
        fprintf(fp, "      \"deviceId\": "); fprint_json_escaped(fp, pr->device_id); fprintf(fp, ",\n");
        fprintf(fp, "      \"username\": "); fprint_json_escaped(fp, pr->username); fprintf(fp, ",\n");
        fprintf(fp, "      \"enabled\": %s,\n", pr->enabled ? "true" : "false");
        fprintf(fp, "      \"createdAt\": %lld,\n", pr->created_at);
        fprintf(fp, "      \"printB64\": "); fprint_json_escaped(fp, pr->print_b64); fprintf(fp, "\n");
        fprintf(fp, "    }%s\n", (i + 1 < store->count) ? "," : "");
    }
    fprintf(fp, "  ]\n}\n");
    fflush(fp);
    fsync(fd);
    fclose(fp);
    chmod(tmp_path, 0600);
    if (rename(tmp_path, path) != 0) {
        unlink(tmp_path);
        snprintf(err_msg, err_sz, "Failed atomically replacing store.");
        return -1;
    }
    return 0;
}

static void generate_profile_id(char *out, size_t out_sz) {
    unsigned char buf[8];
    arc4random_buf(buf, sizeof(buf));
    snprintf(out, out_sz, "%02x%02x%02x%02x-%02x%02x%02x%02x",
             buf[0], buf[1], buf[2], buf[3], buf[4], buf[5], buf[6], buf[7]);
}

static void device_usb_ids(FpDevice *dev, guint16 *vid, guint16 *pid, guint8 *bus, guint8 *addr) {
    *vid = 0; *pid = 0; *bus = 0; *addr = 0;
    GUsbDevice *usb = NULL;
    g_object_get(dev, "fpi-usb-device", &usb, NULL);
    if (usb) {
        *vid = g_usb_device_get_vid(usb);
        *pid = g_usb_device_get_pid(usb);
        *bus = g_usb_device_get_bus(usb);
        *addr = g_usb_device_get_address(usb);
        g_object_unref(usb);
    }
}

static const char *vendor_name_for_vid(guint16 vid) {
    switch (vid) {
        case 0x06CB: return "Synaptics";
        case 0x27C6: return "Goodix";
        case 0x04F3: return "ELAN";
        case 0x1C7A: return "EgisTec / LighTuning";
        case 0x10A5: return "Fingerprint Cards (FPC)";
        case 0x2808: return "FocalTech";
        case 0x0BDA:
        case 0x2541: return "Realtek";
        case 0x3274: return "Microarray / Realtek";
        case 0x138A: return "Validity / Synaptics";
        case 0x147E:
        case 0x0483: return "UPEK";
        case 0x045E:
        case 0x05BA: return "DigitalPersona";
        case 0x08FF: return "AuthenTec";
        case 0x298D: return "NextBiometrics";
        case 0x1162: return "SecuGen";
        case 0x061A: return "Veridicom";
        case 0x347D: return "Blestech / Betterlife";
        default: return "USB Biometric Vendor";
    }
}

static FpDevice *select_device(FpContext *ctx, const char *driver_filter, const char *dev_id_filter) {
    GPtrArray *devs = fp_context_get_devices(ctx);
    if (!devs || devs->len == 0) return NULL;
    for (guint i = 0; i < devs->len; i++) {
        FpDevice *d = g_ptr_array_index(devs, i);
        const char *drv = fp_device_get_driver(d);
        const char *did = fp_device_get_device_id(d);
        if (driver_filter && driver_filter[0] && g_strcmp0(drv, driver_filter) != 0) continue;
        if (dev_id_filter && dev_id_filter[0] && g_strcmp0(did, dev_id_filter) != 0) continue;
        return d;
    }
    return NULL;
}

static gboolean device_is_moc(FpDevice *d) {
    if (glance_fp_is_host_matched(d)) return FALSE;
    return fp_device_has_feature(d, FP_DEVICE_FEATURE_STORAGE) ||
           !fp_device_has_feature(d, FP_DEVICE_FEATURE_CAPTURE);
}

static const char *host_matcher_name(FpDevice *d) {
    return glance_fp_is_host_matched(d) ? "Host-SIGFM" : "Host-NBIS";
}

static int cmd_scan(int json_mode) {
    FpContext *ctx = fp_context_new();
    glance_fp_enumerate(ctx);
    GPtrArray *devs = fp_context_get_devices(ctx);
    guint n = devs ? devs->len : 0;

    if (!json_mode) {
        printf("Detected %u libfprint USB fingerprint sensor(s):\n", n);
        for (guint i = 0; i < n; i++) {
            FpDevice *d = g_ptr_array_index(devs, i);
            guint16 vid, pid;
            guint8 bus, addr;
            device_usb_ids(d, &vid, &pid, &bus, &addr);
            gboolean is_moc = device_is_moc(d);
            printf("  %04x:%04x  %-14s  id=%-8s  %s [%s]\n",
                   vid, pid,
                   fp_device_get_driver(d),
                   fp_device_get_device_id(d),
                   fp_device_get_name(d),
                   is_moc ? "Match-on-Chip" : host_matcher_name(d));
        }
        g_object_unref(ctx);
        return 0;
    }

    char summary[256];
    if (n > 0) {
        FpDevice *d0 = g_ptr_array_index(devs, 0);
        snprintf(summary, sizeof(summary), "Detected %s (%s) via libfprint.",
                 fp_device_get_name(d0), fp_device_get_driver(d0));
    } else {
        snprintf(summary, sizeof(summary), "No libfprint USB fingerprint reader detected on USB.");
    }

    printf("{\"summary\":"); print_json_escaped(summary);
    printf(",\"supportedCount\":%u,\"unsupportedCount\":0", n);
    printf(",\"recommended\":");
    if (n == 0) {
        printf("null");
    } else {
        FpDevice *d = g_ptr_array_index(devs, 0);
        guint16 vid, pid; guint8 bus, addr;
        device_usb_ids(d, &vid, &pid, &bus, &addr);
        char vid_s[8], pid_s[8];
        snprintf(vid_s, sizeof(vid_s), "%04x", vid);
        snprintf(pid_s, sizeof(pid_s), "%04x", pid);
        printf("{\"vid\":\"%s\",\"pid\":\"%s\",\"driver\":", vid_s, pid_s);
        print_json_escaped(fp_device_get_driver(d));
        printf(",\"deviceId\":"); print_json_escaped(fp_device_get_device_id(d));
        printf(",\"product\":"); print_json_escaped(fp_device_get_name(d));
        printf(",\"status\":\"FP_READY\",\"backend\":\"libfprint\"}");
    }
    printf(",\"devices\":[");
    for (guint i = 0; i < n; i++) {
        FpDevice *d = g_ptr_array_index(devs, i);
        guint16 vid, pid; guint8 bus, addr;
        device_usb_ids(d, &vid, &pid, &bus, &addr);
        gboolean is_moc = device_is_moc(d);
        gboolean has_identify = fp_device_has_feature(d, FP_DEVICE_FEATURE_IDENTIFY);
        const char *scan_type = (fp_device_get_scan_type(d) == FP_SCAN_TYPE_SWIPE) ? "swipe" : "press";
        char reason[256];
        snprintf(reason, sizeof(reason),
                 "Supported libfprint driver '%s' (%s)",
                 fp_device_get_driver(d),
                 is_moc ? "Match-on-Chip hardware matching"
                        : glance_fp_is_host_matched(d) ? "SIGFM feature matching on this Mac"
                                                       : "NIST NBIS minutiae matching");

        if (i > 0) putchar(',');
        printf("{\"vid\":\"%04x\",\"pid\":\"%04x\",\"bus\":%u,\"addr\":%u,\"address\":%u,\"portPath\":\"%u-%u\"",
               vid, pid, bus, addr, addr, bus, addr);
        printf(",\"manufacturer\":"); print_json_escaped(vendor_name_for_vid(vid));
        printf(",\"product\":"); print_json_escaped(fp_device_get_name(d));
        printf(",\"family\":"); print_json_escaped(fp_device_get_name(d));
        printf(",\"backend\":\"libfprint\"");
        printf(",\"driver\":"); print_json_escaped(fp_device_get_driver(d));
        printf(",\"deviceId\":"); print_json_escaped(fp_device_get_device_id(d));
        printf(",\"scanType\":\"%s\"", scan_type);
        printf(",\"isMoc\":%s", is_moc ? "true" : "false");
        printf(",\"hasStorage\":%s", fp_device_has_feature(d, FP_DEVICE_FEATURE_STORAGE) ? "true" : "false");
        printf(",\"supportsIdentify\":%s", has_identify ? "true" : "false");
        printf(",\"enrollStages\":%d", fp_device_get_nr_enroll_stages(d));
        printf(",\"status\":\"FP_READY\",\"supported\":true,\"claimable\":true");
        printf(",\"reason\":"); print_json_escaped(reason);
        putchar('}');
    }
    printf("]}\n");

    g_object_unref(ctx);
    return 0;
}

static int cmd_list(const char *username, const char *store_path, int root_only, int json_mode) {
    ProfileStore *store = (ProfileStore *)calloc(1, sizeof(*store));
    if (!store) return 2;
    char err[256] = {0};
    if (load_store(store_path, root_only, 1, store, err, sizeof(err)) != 0) {
        free(store);
        emit_error(json_mode, err);
        return 2;
    }
    if (!json_mode) {
        printf("Stored libfprint profiles (%d):\n", store->count);
        for (int i = 0; i < store->count; i++) {
            const StoredProfile *pr = &store->items[i];
            if (username && username[0] && strcmp(pr->username, username) != 0) continue;
            printf("  %s  %-20s  driver=%s  enabled=%s\n",
                   pr->id, pr->name, pr->driver, pr->enabled ? "true" : "false");
        }
        free(store);
        return 0;
    }

    printf("{\"backend\":\"libfprint\",\"profiles\":[");
    int first = 1;
    for (int i = 0; i < store->count; i++) {
        const StoredProfile *pr = &store->items[i];
        if (username && username[0] && strcmp(pr->username, username) != 0) continue;
        if (!first) putchar(',');
        first = 0;
        printf("{\"id\":"); print_json_escaped(pr->id);
        printf(",\"name\":"); print_json_escaped(pr->name);
        printf(",\"finger\":"); print_json_escaped(pr->finger);
        printf(",\"driver\":"); print_json_escaped(pr->driver);
        printf(",\"deviceId\":"); print_json_escaped(pr->device_id);
        printf(",\"username\":"); print_json_escaped(pr->username);
        printf(",\"backend\":\"libfprint\"");
        printf(",\"enabled\":%s,\"createdAt\":%lld}",
               pr->enabled ? "true" : "false", pr->created_at);
    }
    printf("]}\n");
    free(store);
    return 0;
}

typedef struct {
    int json_mode;
    int total_stages;
} EnrollCtx;

static const char *retry_slug(GError *err) {
    if (!err) return "general";
    if (err->domain != FP_DEVICE_RETRY) return "general";
    switch (err->code) {
        case FP_DEVICE_RETRY_TOO_SHORT: return "too-short";
        case FP_DEVICE_RETRY_CENTER_FINGER: return "center-finger";
        case FP_DEVICE_RETRY_REMOVE_FINGER: return "remove-finger";
        case FP_DEVICE_RETRY_TOO_FAST: return "too-fast";
        default: return "general";
    }
}

static void on_enroll_progress(FpDevice *dev, gint completed, FpPrint *print, gpointer user_data, GError *err) {
    (void)dev;
    (void)print;
    EnrollCtx *ec = (EnrollCtx *)user_data;
    int total = ec->total_stages > 0 ? ec->total_stages : 8;
    int pct = (completed * 100) / total;
    if (pct > 100) pct = 100;
    if (err) {
        if (ec->json_mode) {
            printf("{\"event\":\"retry\",\"code\":");
            print_json_escaped(retry_slug(err));
            printf(",\"message\":");
            print_json_escaped(err->message);
            printf("}\n");
            fflush(stdout);
        } else {
            printf("Retry scan: %s\n", err->message);
        }
        return;
    }
    if (ec->json_mode) {
        printf("{\"event\":\"enroll_progress\",\"stage\":%d,\"total\":%d,\"percent\":%d}\n",
               completed, total, pct);
        fflush(stdout);
    } else {
        printf("Touch progress: %d/%d (%d%%)\n", completed, total, pct);
    }
}

static int cmd_enroll(const char *username, const char *store_path, const char *label,
                      const char *finger_slug, const char *driver_filter,
                      const char *device_id_filter, int timeout_sec, int json_mode) {
    if (!valid_username(username)) {
        emit_error(json_mode, "Invalid username.");
        return 2;
    }
    char clean_name[128];
    sanitize_label(label, clean_name, sizeof(clean_name), "Fingerprint");
    const char *fslug = (finger_slug && finger_slug[0]) ? finger_slug : "right-index-finger";

    int lock_fd = acquire_fp_lock(username);
    if (lock_fd < 0) {
        emit_error(json_mode, lock_fd == -2 ? "Another fingerprint operation is active." : "Failed acquiring lockfile.");
        return 2;
    }

    ProfileStore *store = (ProfileStore *)calloc(1, sizeof(*store));
    if (!store) {
        release_fp_lock(lock_fd);
        emit_error(json_mode, "Out of memory.");
        return 2;
    }
    char err_msg[256] = {0};
    if (load_store(store_path, 0, 1, store, err_msg, sizeof(err_msg)) != 0) {
        free(store);
        release_fp_lock(lock_fd);
        emit_error(json_mode, err_msg);
        return 2;
    }
    if (store->count >= MAX_PROFILES) {
        free(store);
        release_fp_lock(lock_fd);
        emit_error(json_mode, "Maximum enrolled fingerprint profiles reached.");
        return 2;
    }

    FpContext *ctx = fp_context_new();
    glance_fp_enumerate(ctx);
    FpDevice *dev = select_device(ctx, driver_filter, device_id_filter);
    if (!dev) {
        g_object_unref(ctx);
        free(store);
        release_fp_lock(lock_fd);
        emit_error(json_mode, "No compatible libfprint USB fingerprint sensor detected.");
        return 2;
    }

    GCancellable *cancel = g_cancellable_new();
    Watchdog wd;
    watchdog_start(&wd, cancel, timeout_sec > 0 ? timeout_sec : 120);

    GError *gerr = NULL;
    if (!fp_device_open_sync(dev, cancel, &gerr)) {
        char msg[256];
        snprintf(msg, sizeof(msg), "Failed opening %s: %s",
                 fp_device_get_name(dev), gerr ? gerr->message : "open error");
        if (gerr) g_error_free(gerr);
        watchdog_stop(&wd);
        g_object_unref(cancel);
        g_object_unref(ctx);
        free(store);
        release_fp_lock(lock_fd);
        emit_error(json_mode, msg);
        return 2;
    }

    FpPrint *tmpl = fp_print_new(dev);
    fp_print_set_finger(tmpl, parse_finger(fslug));
    fp_print_set_username(tmpl, username);
    fp_print_set_description(tmpl, clean_name);

    time_t now = time(NULL);
    struct tm tmb;
    localtime_r(&now, &tmb);
    GDate *date = g_date_new_dmy((GDateDay)tmb.tm_mday, (GDateMonth)(tmb.tm_mon + 1), (GDateYear)(tmb.tm_year + 1900));
    fp_print_set_enroll_date(tmpl, date);
    g_date_free(date);

    EnrollCtx ectx;
    ectx.json_mode = json_mode;
    ectx.total_stages = fp_device_get_nr_enroll_stages(dev);

    if (json_mode) {
        printf("{\"event\":\"enroll_start\",\"driver\":");
        print_json_escaped(fp_device_get_driver(dev));
        printf(",\"deviceId\":");
        print_json_escaped(fp_device_get_device_id(dev));
        printf(",\"total\":%d,\"scanType\":\"%s\"}\n",
               ectx.total_stages,
               fp_device_get_scan_type(dev) == FP_SCAN_TYPE_SWIPE ? "swipe" : "press");
        fflush(stdout);
    }

    FpPrint *enrolled = fp_device_enroll_sync(dev, tmpl, cancel, on_enroll_progress, &ectx, &gerr);
    watchdog_stop(&wd);

    GError *cerr = NULL;
    fp_device_close_sync(dev, NULL, &cerr);
    if (cerr) g_error_free(cerr);

    if (!enrolled) {
        char msg[256];
        snprintf(msg, sizeof(msg), "%s", gerr ? gerr->message : "Fingerprint enrollment failed.");
        if (gerr) g_error_free(gerr);
        g_object_unref(cancel);
        g_object_unref(ctx);
        free(store);
        release_fp_lock(lock_fd);
        emit_error(json_mode, msg);
        return 1;
    }

    guchar *blob = NULL;
    gsize blob_len = 0;
    if (!fp_print_serialize(enrolled, &blob, &blob_len, &gerr) || !blob || blob_len == 0) {
        char msg[256];
        snprintf(msg, sizeof(msg), "Failed serializing enrolled print: %s",
                 gerr ? gerr->message : "unknown");
        if (gerr) g_error_free(gerr);
        if (blob) g_free(blob);
        g_object_unref(enrolled);
        g_object_unref(cancel);
        g_object_unref(ctx);
        free(store);
        release_fp_lock(lock_fd);
        emit_error(json_mode, msg);
        return 2;
    }

    StoredProfile *np = (StoredProfile *)calloc(1, sizeof(*np));
    if (!np) {
        g_free(blob);
        g_object_unref(enrolled);
        g_object_unref(cancel);
        g_object_unref(ctx);
        free(store);
        release_fp_lock(lock_fd);
        return 2;
    }
    generate_profile_id(np->id, sizeof(np->id));
    snprintf(np->name, sizeof(np->name), "%s", clean_name);
    snprintf(np->finger, sizeof(np->finger), "%s", fslug);
    snprintf(np->driver, sizeof(np->driver), "%s", fp_device_get_driver(dev));
    snprintf(np->device_id, sizeof(np->device_id), "%s", fp_device_get_device_id(dev));
    snprintf(np->username, sizeof(np->username), "%s", username);
    np->enabled = 1;
    np->created_at = (long long)now;

    int enc_rc = b64_encode(blob, blob_len, np->print_b64, sizeof(np->print_b64));
    g_free(blob);
    g_object_unref(enrolled);
    g_object_unref(cancel);
    g_object_unref(ctx);

    if (enc_rc != 0) {
        free(np);
        free(store);
        release_fp_lock(lock_fd);
        emit_error(json_mode, "Serialized fingerprint exceeds safe limit.");
        return 2;
    }

    store->items[store->count++] = *np;
    if (save_store(store_path, store, err_msg, sizeof(err_msg)) != 0) {
        free(np);
        free(store);
        release_fp_lock(lock_fd);
        emit_error(json_mode, err_msg);
        return 2;
    }
    release_fp_lock(lock_fd);

    if (json_mode) {
        printf("{\"event\":\"enrolled\",\"profile\":{\"id\":");
        print_json_escaped(np->id);
        printf(",\"name\":"); print_json_escaped(np->name);
        printf(",\"finger\":"); print_json_escaped(np->finger);
        printf(",\"driver\":"); print_json_escaped(np->driver);
        printf(",\"deviceId\":"); print_json_escaped(np->device_id);
        printf(",\"username\":"); print_json_escaped(np->username);
        printf(",\"backend\":\"libfprint\",\"enabled\":true,\"createdAt\":%lld}}\n", np->created_at);
    } else {
        printf("Enrolled %s (%s) cleanly.\n", np->name, np->driver);
    }
    free(np);
    free(store);
    return 0;
}

static int cmd_set_enabled(const char *store_path, const char *id, int enabled, int json_mode) {
    if (!valid_id(id)) {
        emit_error(json_mode, "Invalid profile id.");
        return 2;
    }
    ProfileStore *store = (ProfileStore *)calloc(1, sizeof(*store));
    if (!store) return 2;
    char err[256] = {0};
    if (load_store(store_path, 0, 0, store, err, sizeof(err)) != 0) {
        free(store);
        emit_error(json_mode, err);
        return 2;
    }
    int found = 0;
    for (int i = 0; i < store->count; i++) {
        if (strcmp(store->items[i].id, id) == 0) {
            store->items[i].enabled = enabled ? 1 : 0;
            found = 1;
            break;
        }
    }
    if (!found) {
        free(store);
        emit_error(json_mode, "Profile id not found.");
        return 2;
    }
    if (save_store(store_path, store, err, sizeof(err)) != 0) {
        free(store);
        emit_error(json_mode, err);
        return 2;
    }
    free(store);
    if (json_mode) {
        printf("{\"event\":\"updated\",\"id\":"); print_json_escaped(id);
        printf(",\"enabled\":%s}\n", enabled ? "true" : "false");
    }
    return 0;
}

static int cmd_rename(const char *store_path, const char *id, const char *new_name, int json_mode) {
    if (!valid_id(id)) {
        emit_error(json_mode, "Invalid profile id.");
        return 2;
    }
    char clean_name[128];
    sanitize_label(new_name, clean_name, sizeof(clean_name), "Fingerprint");
    ProfileStore *store = (ProfileStore *)calloc(1, sizeof(*store));
    if (!store) return 2;
    char err[256] = {0};
    if (load_store(store_path, 0, 0, store, err, sizeof(err)) != 0) {
        free(store);
        emit_error(json_mode, err);
        return 2;
    }
    int found = 0;
    for (int i = 0; i < store->count; i++) {
        if (strcmp(store->items[i].id, id) == 0) {
            snprintf(store->items[i].name, sizeof(store->items[i].name), "%s", clean_name);
            found = 1;
            break;
        }
    }
    if (!found) {
        free(store);
        emit_error(json_mode, "Profile id not found.");
        return 2;
    }
    if (save_store(store_path, store, err, sizeof(err)) != 0) {
        free(store);
        emit_error(json_mode, err);
        return 2;
    }
    free(store);
    if (json_mode) {
        printf("{\"event\":\"renamed\",\"id\":"); print_json_escaped(id);
        printf(",\"name\":"); print_json_escaped(clean_name);
        printf("}\n");
    }
    return 0;
}

static int cmd_delete(const char *username, const char *store_path, const char *id, int json_mode) {
    if (!valid_id(id)) {
        emit_error(json_mode, "Invalid profile id.");
        return 2;
    }
    int lock_fd = acquire_fp_lock(username);
    if (lock_fd < 0) {
        emit_error(json_mode, "Failed acquiring lockfile.");
        return 2;
    }
    ProfileStore *store = (ProfileStore *)calloc(1, sizeof(*store));
    if (!store) {
        release_fp_lock(lock_fd);
        return 2;
    }
    char err[256] = {0};
    if (load_store(store_path, 0, 0, store, err, sizeof(err)) != 0) {
        free(store);
        release_fp_lock(lock_fd);
        emit_error(json_mode, err);
        return 2;
    }
    int idx = -1;
    for (int i = 0; i < store->count; i++) {
        if (strcmp(store->items[i].id, id) == 0) { idx = i; break; }
    }
    if (idx < 0) {
        free(store);
        release_fp_lock(lock_fd);
        emit_error(json_mode, "Profile id not found.");
        return 2;
    }

    int chip_deleted = 0;
    unsigned char *blob = (unsigned char *)malloc(MAX_BLOB_BYTES);
    size_t blob_len = 0;
    if (blob && b64_decode(store->items[idx].print_b64, blob, MAX_BLOB_BYTES, &blob_len) == 0) {
        FpContext *ctx = fp_context_new();
        glance_fp_enumerate(ctx);
        FpDevice *dev = select_device(ctx, store->items[idx].driver, store->items[idx].device_id);
        if (dev && fp_device_has_feature(dev, FP_DEVICE_FEATURE_STORAGE_DELETE)) {
            GError *gerr = NULL;
            FpPrint *p = fp_print_deserialize(blob, blob_len, &gerr);
            if (gerr) { g_error_free(gerr); gerr = NULL; }
            if (p) {
                if (fp_device_open_sync(dev, NULL, &gerr)) {
                    chip_deleted = fp_device_delete_print_sync(dev, p, NULL, &gerr) ? 1 : 0;
                    if (gerr) { g_error_free(gerr); gerr = NULL; }
                    fp_device_close_sync(dev, NULL, &gerr);
                    if (gerr) { g_error_free(gerr); gerr = NULL; }
                }
                if (gerr) { g_error_free(gerr); gerr = NULL; }
                g_object_unref(p);
            }
        }
        g_object_unref(ctx);
    }
    free(blob);

    for (int i = idx; i + 1 < store->count; i++) {
        store->items[i] = store->items[i + 1];
    }
    store->count--;

    if (save_store(store_path, store, err, sizeof(err)) != 0) {
        free(store);
        release_fp_lock(lock_fd);
        emit_error(json_mode, err);
        return 2;
    }
    free(store);
    release_fp_lock(lock_fd);

    if (json_mode) {
        printf("{\"event\":\"deleted\",\"id\":"); print_json_escaped(id);
        printf(",\"chipDeleted\":%s}\n", chip_deleted ? "true" : "false");
    } else {
        printf("Deleted %s.\n", id);
    }
    return 0;
}

typedef struct {
    int json_mode;
} MatchCtx;

static void on_match_cb(FpDevice *dev, FpPrint *match, FpPrint *scanned, gpointer user_data, GError *err) {
    (void)dev;
    (void)scanned;
    MatchCtx *mc = (MatchCtx *)user_data;
    if (err && mc->json_mode) {
        printf("{\"event\":\"retry\",\"code\":");
        print_json_escaped(retry_slug(err));
        printf(",\"message\":");
        print_json_escaped(err->message);
        printf("}\n");
        fflush(stdout);
    } else if (!match && !err && mc->json_mode) {
        printf("{\"event\":\"no_match_scan\"}\n");
        fflush(stdout);
    }
}

static int cmd_verify(const char *username, const char *store_path, int root_only,
                      const char *driver_filter, int max_attempts, int timeout_sec, int json_mode) {
    if (!valid_username(username)) {
        emit_error(json_mode, "Invalid username.");
        return 2;
    }
    if (!store_path || !store_path[0]) {
        emit_error(json_mode, "Missing --store path.");
        return 2;
    }

    ProfileStore *store = (ProfileStore *)calloc(1, sizeof(*store));
    if (!store) return 2;
    char err_msg[256] = {0};
    /* Fail closed on missing or insecure store BEFORE opening any hardware */
    if (load_store(store_path, root_only, 0, store, err_msg, sizeof(err_msg)) != 0) {
        free(store);
        emit_error(json_mode, err_msg);
        return 2;
    }

    /* Quick fail-closed check before touching USB hardware */
    int user_enabled_count = 0;
    for (int i = 0; i < store->count; i++) {
        if (store->items[i].enabled && strcmp(store->items[i].username, username) == 0) {
            user_enabled_count++;
        }
    }
    if (user_enabled_count == 0) {
        free(store);
        emit_error(json_mode, "No enabled enrolled fingerprints found for this user.");
        return 2;
    }

    int lock_fd = acquire_fp_lock(username);
    if (lock_fd < 0) {
        free(store);
        emit_error(json_mode, lock_fd == -2 ? "Fingerprint sensor is busy." : "Failed acquiring lockfile.");
        return 2;
    }

    FpContext *ctx = fp_context_new();
    glance_fp_enumerate(ctx);
    GPtrArray *devs = fp_context_get_devices(ctx);
    guint ndevs = devs ? devs->len : 0;
    if (ndevs == 0) {
        g_object_unref(ctx);
        free(store);
        release_fp_lock(lock_fd);
        emit_error(json_mode, "No libfprint USB fingerprint sensor detected.");
        return 2;
    }

    /* Select a connected device that has at least one matching enabled allowlisted print */
    FpDevice *target_dev = NULL;
    GPtrArray *gallery = g_ptr_array_new_with_free_func(g_object_unref);
    int gallery_idx[MAX_PROFILES];
    int gallery_count = 0;
    unsigned char *blob = (unsigned char *)malloc(MAX_BLOB_BYTES);

    for (guint d = 0; d < ndevs && !target_dev && blob; d++) {
        FpDevice *cand = g_ptr_array_index(devs, d);
        const char *drv = fp_device_get_driver(cand);
        const char *did = fp_device_get_device_id(cand);
        if (driver_filter && driver_filter[0] && g_strcmp0(drv, driver_filter) != 0) continue;

        for (int i = 0; i < store->count; i++) {
            const StoredProfile *pr = &store->items[i];
            if (!pr->enabled) continue;
            if (strcmp(pr->username, username) != 0) continue;
            if (strcmp(pr->driver, drv) != 0) continue;
            if (strcmp(pr->device_id, did) != 0) continue;

            size_t blob_len = 0;
            if (b64_decode(pr->print_b64, blob, MAX_BLOB_BYTES, &blob_len) != 0) continue;
            GError *derr = NULL;
            FpPrint *fp = fp_print_deserialize(blob, blob_len, &derr);
            if (derr) { g_error_free(derr); derr = NULL; }
            if (!fp) continue;

            /* Enforce exact cryptographic/metadata binding inside FpPrint blob too */
            if (g_strcmp0(fp_print_get_driver(fp), drv) != 0 ||
                g_strcmp0(fp_print_get_device_id(fp), did) != 0 ||
                g_strcmp0(fp_print_get_username(fp), username) != 0 ||
                !fp_print_compatible(fp, cand)) {
                g_object_unref(fp);
                continue;
            }
            g_ptr_array_add(gallery, fp);
            gallery_idx[gallery_count++] = i;
        }
        if (gallery->len > 0) {
            target_dev = cand;
        }
    }
    free(blob);

    if (!target_dev || gallery->len == 0) {
        g_ptr_array_unref(gallery);
        g_object_unref(ctx);
        free(store);
        release_fp_lock(lock_fd);
        emit_error(json_mode, "No enabled enrolled fingerprints match connected sensor.");
        return 2;
    }

    GCancellable *cancel = g_cancellable_new();
    Watchdog wd;
    watchdog_start(&wd, cancel, timeout_sec > 0 ? timeout_sec : 18);

    GError *gerr = NULL;
    if (!fp_device_open_sync(target_dev, cancel, &gerr)) {
        char msg[256];
        snprintf(msg, sizeof(msg), "Failed opening %s: %s",
                 fp_device_get_name(target_dev), gerr ? gerr->message : "open error");
        if (gerr) g_error_free(gerr);
        watchdog_stop(&wd);
        g_object_unref(cancel);
        g_ptr_array_unref(gallery);
        g_object_unref(ctx);
        free(store);
        release_fp_lock(lock_fd);
        emit_error(json_mode, msg);
        return 2;
    }

    if (json_mode) {
        printf("{\"event\":\"listening\",\"driver\":");
        print_json_escaped(fp_device_get_driver(target_dev));
        printf(",\"profiles\":%u}\n", gallery->len);
        fflush(stdout);
    }

    gboolean can_identify = fp_device_has_feature(target_dev, FP_DEVICE_FEATURE_IDENTIFY);
    int attempts = (max_attempts > 0 && max_attempts <= 10) ? max_attempts : 3;
    int matched_profile_idx = -1;
    int rc = 1;
    MatchCtx mctx = { .json_mode = json_mode };

    for (int att = 1; att <= attempts; att++) {
        if (g_cancellable_is_cancelled(cancel)) break;
        if (can_identify) {
            FpPrint *matched = NULL;
            FpPrint *scanned = NULL;
            gboolean ok = fp_device_identify_sync(target_dev, gallery, cancel, on_match_cb, &mctx,
                                                  &matched, &scanned, &gerr);
            if (scanned) g_object_unref(scanned);
            if (ok && matched) {
                for (guint gi = 0; gi < gallery->len; gi++) {
                    FpPrint *allow = g_ptr_array_index(gallery, gi);
                    if (matched == allow || fp_print_equal(matched, allow)) {
                        matched_profile_idx = gallery_idx[gi];
                        break;
                    }
                }
                g_object_unref(matched);
                if (matched_profile_idx >= 0) {
                    rc = 0;
                    break;
                }
            } else {
                if (matched) g_object_unref(matched);
                if (gerr) {
                    int is_retry = (gerr->domain == FP_DEVICE_RETRY);
                    g_error_free(gerr);
                    gerr = NULL;
                    if (!is_retry && g_cancellable_is_cancelled(cancel)) break;
                    if (!is_retry) {
                        rc = 2;
                        break;
                    }
                }
            }
        } else {
            /* Single-verify fallback: try allowlisted prints cleanly */
            for (guint gi = 0; gi < gallery->len; gi++) {
                if (g_cancellable_is_cancelled(cancel)) break;
                FpPrint *allow = g_ptr_array_index(gallery, gi);
                gboolean did_match = FALSE;
                FpPrint *scanned = NULL;
                gboolean ok = fp_device_verify_sync(target_dev, allow, cancel, on_match_cb, &mctx,
                                                    &did_match, &scanned, &gerr);
                if (scanned) g_object_unref(scanned);
                if (ok && did_match) {
                    matched_profile_idx = gallery_idx[gi];
                    rc = 0;
                    break;
                }
                if (gerr) {
                    int is_retry = (gerr->domain == FP_DEVICE_RETRY);
                    g_error_free(gerr);
                    gerr = NULL;
                    if (!is_retry) {
                        rc = g_cancellable_is_cancelled(cancel) ? 1 : 2;
                        break;
                    }
                }
            }
            if (rc == 0 || rc == 2) break;
        }
        if (att < attempts && !g_cancellable_is_cancelled(cancel) && json_mode) {
            printf("{\"event\":\"retry\",\"code\":\"no_match\",\"message\":\"Fingerprint not recognized (%d/%d)\"}\n",
                   att, attempts);
            fflush(stdout);
        }
    }

    watchdog_stop(&wd);
    GError *cerr = NULL;
    fp_device_close_sync(target_dev, NULL, &cerr);
    if (cerr) g_error_free(cerr);

    if (rc == 0 && matched_profile_idx >= 0) {
        const StoredProfile *m = &store->items[matched_profile_idx];
        if (json_mode) {
            printf("{\"event\":\"match\",\"id\":"); print_json_escaped(m->id);
            printf(",\"name\":"); print_json_escaped(m->name);
            printf(",\"driver\":"); print_json_escaped(m->driver);
            printf(",\"backend\":\"libfprint\"}\n");
        } else {
            printf("MATCH %s (%s)\n", m->name, m->driver);
        }
    } else if (rc == 1) {
        if (json_mode) {
            printf("{\"event\":\"no_match\",\"timedOut\":%s,\"cancelled\":%s}\n",
                   wd.timed_out ? "true" : "false", wd.signalled ? "true" : "false");
        } else {
            printf("NO_MATCH\n");
        }
    } else {
        emit_error(json_mode, "Sensor verification error.");
    }

    g_object_unref(cancel);
    g_ptr_array_unref(gallery);
    g_object_unref(ctx);
    free(store);
    release_fp_lock(lock_fd);
    return rc;
}

static void usage(void) {
    fprintf(stderr,
            "Usage:\n"
            "  fp_tool scan [--json]\n"
            "  fp_tool list --user <u > [--store <path>] [--root-only] [--json]\n"
            "  fp_tool enroll --user <u > [--store <path>] --name <label> [--finger <slug>] [--driver <d>] [--device-id <id>] [--timeout <sec>] [--json]\n"
            "  fp_tool set-enabled --user <u > [--store <path>] --id <id> --enabled <true|false> [--json]\n"
            "  fp_tool rename --user <u > [--store <path>] --id <id> --name <label> [--json]\n"
            "  fp_tool delete --user <u > [--store <path>] --id <id> [--json]\n"
            "  fp_tool verify --user <u > --store <path> [--root-only] [--driver <d>] [--max-attempts <n>] [--timeout <sec>] [--json]\n");
}

int main(int argc, char **argv) {
    if (argc < 2) { usage(); return 2; }
    const char *cmd = argv[1];
    const char *username = NULL;
    const char *store_path = NULL;
    const char *label = "Fingerprint";
    const char *finger = "right-index-finger";
    const char *driver = NULL;
    const char *device_id = NULL;
    const char *id = NULL;
    int enabled = 1;
    int has_enabled = 0;
    int root_only = 0;
    int json_mode = 0;
    int max_attempts = 3;
    int timeout_sec = 0;

    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--json") == 0) json_mode = 1;
        else if (strcmp(argv[i], "--root-only") == 0) root_only = 1;
        else if (strcmp(argv[i], "--user") == 0 && i + 1 < argc) username = argv[++i];
        else if (strcmp(argv[i], "--store") == 0 && i + 1 < argc) store_path = argv[++i];
        else if (strcmp(argv[i], "--name") == 0 && i + 1 < argc) label = argv[++i];
        else if (strcmp(argv[i], "--finger") == 0 && i + 1 < argc) finger = argv[++i];
        else if (strcmp(argv[i], "--driver") == 0 && i + 1 < argc) driver = argv[++i];
        else if (strcmp(argv[i], "--device-id") == 0 && i + 1 < argc) device_id = argv[++i];
        else if (strcmp(argv[i], "--id") == 0 && i + 1 < argc) id = argv[++i];
        else if (strcmp(argv[i], "--enabled") == 0 && i + 1 < argc) {
            const char *v = argv[++i];
            enabled = (strcmp(v, "true") == 0 || strcmp(v, "1") == 0);
            has_enabled = 1;
        } else if (strcmp(argv[i], "--max-attempts") == 0 && i + 1 < argc) max_attempts = atoi(argv[++i]);
        else if (strcmp(argv[i], "--timeout") == 0 && i + 1 < argc) timeout_sec = atoi(argv[++i]);
        else { usage(); return 2; }
    }

    if (strcmp(cmd, "scan") == 0) {
        return cmd_scan(json_mode);
    }

    if (!username) {
        struct passwd *pw = getpwuid(getuid());
        username = (pw && pw->pw_name) ? pw->pw_name : getenv("USER");
    }

    char resolved_store[PATH_MAX];
    if (!store_path && strcmp(cmd, "verify") != 0) {
        if (resolve_default_store_path(username, root_only, resolved_store, sizeof(resolved_store)) != 0) {
            emit_error(json_mode, "Invalid user or store path.");
            return 2;
        }
        store_path = resolved_store;
    }

    if (strcmp(cmd, "list") == 0) {
        return cmd_list(username, store_path, root_only, json_mode);
    } else if (strcmp(cmd, "enroll") == 0) {
        return cmd_enroll(username, store_path, label, finger, driver, device_id,
                          timeout_sec > 0 ? timeout_sec : 60, json_mode);
    } else if (strcmp(cmd, "set-enabled") == 0) {
        if (!has_enabled) { emit_error(json_mode, "Missing --enabled."); return 2; }
        return cmd_set_enabled(store_path, id, enabled, json_mode);
    } else if (strcmp(cmd, "rename") == 0) {
        return cmd_rename(store_path, id, label, json_mode);
    } else if (strcmp(cmd, "delete") == 0) {
        return cmd_delete(username, store_path, id, json_mode);
    } else if (strcmp(cmd, "verify") == 0) {
        return cmd_verify(username, store_path, root_only, driver, max_attempts,
                          timeout_sec > 0 ? timeout_sec : 18, json_mode);
    }

    usage();
    return 2;
}
