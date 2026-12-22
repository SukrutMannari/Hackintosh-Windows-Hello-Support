/*
 * pam_cvfp.c — Hardened PAM module for Glance Touch ID sudo auth
 *              (Broadcom ControlVault 3/3+ AND multi-vendor libfprint USB).
 *
 * Security invariants:
 *  - Executes ONLY root-owned /usr/local/libexec/glance/cvfp_tool (0755, uid 0)
 *    or root-owned /usr/local/libexec/glance/fp_tool (0755, uid 0) paired with
 *    root-owned /usr/local/libexec/glance/libfprint-2.2.dylib (0755, uid 0),
 *    with a scrubbed environment (PATH=/usr/bin:/bin, HOME=/var/empty).
 *  - Verifies ONLY against root-owned 0600 stores inside 0700 uid-0 dirs under
 *    /Library/Application Support/Glance/pam_fp/.
 *  - Validates username strictly ([A-Za-z0-9._-], no traversal) and verifies
 *    regular-file / non-symlink / ownership metadata before fork/exec.
 *  - Fails closed (returns PAM_AUTHINFO_UNAVAIL or PAM_AUTH_ERR) on any check
 *    failure so normal macOS password / other sufficient rules handle auth.
 */

#include <ctype.h>
#include <errno.h>
#include <pwd.h>
#include <security/pam_appl.h>
#include <security/pam_modules.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <syslog.h>
#include <unistd.h>

#define PAM_SM_AUTH

#define CVFP_LIBEXEC_DIR "/usr/local/libexec/glance"
#define CVFP_HELPER_BIN  "/usr/local/libexec/glance/cvfp_tool"
#define FP_HELPER_BIN    "/usr/local/libexec/glance/fp_tool"
#define FP_DYLIB_PATH    "/usr/local/libexec/glance/libfprint-2.2.dylib"
#define CVFP_PAM_DIR     "/Library/Application Support/Glance/pam_fp"
#define FP_PAM_DIR       "/Library/Application Support/Glance/pam_fp/fprint"

static int is_safe_username(const char *s) {
    if (!s || !s[0]) return 0;
    if (strcmp(s, ".") == 0 || strcmp(s, "..") == 0) return 0;
    size_t len = 0;
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        if (++len >= 64) return 0;
        if (!(isalnum(*p) || *p == '_' || *p == '.' || *p == '-')) {
            return 0;
        }
    }
    return 1;
}

static const char *resolve_console_user(void) {
    static char buf[128];
    struct stat st;
    if (stat("/dev/console", &st) == 0 && st.st_uid != 0) {
        struct passwd *pw = getpwuid(st.st_uid);
        if (pw && pw->pw_name && strcmp(pw->pw_name, "root") != 0 && is_safe_username(pw->pw_name)) {
            snprintf(buf, sizeof(buf), "%s", pw->pw_name);
            return buf;
        }
    }
    return NULL;
}

static int verify_root_dir(const char *path, mode_t forbidden_bits) {
    struct stat st;
    if (lstat(path, &st) != 0) return -1;
    if (!S_ISDIR(st.st_mode)) return -1;
    if (st.st_uid != 0) return -1;
    if ((st.st_mode & forbidden_bits) != 0) return -1;
    return 0;
}

static int verify_root_file(const char *path, mode_t forbidden_bits, int need_exec) {
    struct stat st;
    if (lstat(path, &st) != 0) return -1;
    if (!S_ISREG(st.st_mode)) return -1;
    if (st.st_uid != 0) return -1;
    if ((st.st_mode & forbidden_bits) != 0) return -1;
    if (need_exec && access(path, X_OK) != 0) return -1;
    return 0;
}

static int run_helper_cv3(const char *store_path, int timeout_sec) {
    char timeout_ms_buf[32];
    snprintf(timeout_ms_buf, sizeof(timeout_ms_buf), "%d", timeout_sec * 1000);

    pid_t pid = fork();
    if (pid < 0) return -1;
    if (pid == 0) {
        char *const clean_env[] = {
            "PATH=/usr/bin:/bin",
            "HOME=/var/empty",
            NULL
        };
        execle(CVFP_HELPER_BIN,
               "cvfp_tool",
               "verify",
               "--pam",
               "--store", store_path,
               "--timeout", timeout_ms_buf,
               (char *)NULL,
               clean_env);
        _exit(127);
    }

    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) return -1;
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}

static int run_helper_fp(const char *auth_user, const char *store_path, int timeout_sec) {
    char timeout_sec_buf[32];
    snprintf(timeout_sec_buf, sizeof(timeout_sec_buf), "%d", timeout_sec);

    pid_t pid = fork();
    if (pid < 0) return -1;
    if (pid == 0) {
        char *const clean_env[] = {
            "PATH=/usr/bin:/bin",
            "HOME=/var/empty",
            NULL
        };
        execle(FP_HELPER_BIN,
               "fp_tool",
               "verify",
               "--user", auth_user,
               "--store", store_path,
               "--root-only",
               "--max-attempts", "2",
               "--timeout", timeout_sec_buf,
               (char *)NULL,
               clean_env);
        _exit(127);
    }

    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) return -1;
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}

PAM_EXTERN int
pam_sm_authenticate(pam_handle_t *pamh, int flags, int argc, const char **argv)
{
    (void)flags;

    const char *user = NULL;
    if (pam_get_user(pamh, &user, NULL) != PAM_SUCCESS || !user || !user[0]) {
        return PAM_AUTH_ERR;
    }

    const char *auth_user = user;
    if (strcmp(user, "root") == 0) {
        const char *sudo_user = getenv("SUDO_USER");
        if (sudo_user && sudo_user[0] && strcmp(sudo_user, "root") != 0 && is_safe_username(sudo_user)) {
            auth_user = sudo_user;
        } else {
            const char *cu = resolve_console_user();
            if (cu && cu[0]) {
                auth_user = cu;
            } else {
                const char *login = getlogin();
                if (login && login[0] && strcmp(login, "root") != 0 && is_safe_username(login)) {
                    auth_user = login;
                }
            }
        }
    }

    if (!is_safe_username(auth_user)) {
        syslog(LOG_ERR, "pam_cvfp: invalid target username");
        return PAM_AUTH_ERR;
    }

    int timeout_sec = 12;
    if (argc >= 1 && argv[0] && argv[0][0] >= '0' && argv[0][0] <= '9') {
        long val = strtol(argv[0], NULL, 10);
        if (val >= 3 && val <= 60) {
            timeout_sec = (int)val;
        }
    }

    if (verify_root_dir(CVFP_LIBEXEC_DIR, 0022) != 0) {
        return PAM_AUTHINFO_UNAVAIL;
    }

    int saw_explicit_fail = 0;

    /* 1. Broadcom ControlVault 3/3+ (cvfp_tool) */
    char cv_store[512];
    int n1 = snprintf(cv_store, sizeof(cv_store), "%s/%s.json", CVFP_PAM_DIR, auth_user);
    if (n1 > 0 && (size_t)n1 < sizeof(cv_store) &&
        verify_root_file(CVFP_HELPER_BIN, 0022, 1) == 0 &&
        verify_root_dir(CVFP_PAM_DIR, 0077) == 0 &&
        verify_root_file(cv_store, 0077, 0) == 0) {
        int code = run_helper_cv3(cv_store, timeout_sec);
        if (code == 0) {
            syslog(LOG_INFO, "pam_cvfp: user %s authenticated via ControlVault 3", auth_user);
            return PAM_SUCCESS;
        }
        if (code == 1) {
            saw_explicit_fail = 1;
        }
    }

    /* 2. Multi-vendor USB sensors (fp_tool + root-owned libfprint-2.2.dylib) */
    char fp_store[512];
    int n2 = snprintf(fp_store, sizeof(fp_store), "%s/%s.json", FP_PAM_DIR, auth_user);
    if (n2 > 0 && (size_t)n2 < sizeof(fp_store) &&
        verify_root_file(FP_HELPER_BIN, 0022, 1) == 0 &&
        verify_root_file(FP_DYLIB_PATH, 0022, 0) == 0 &&
        verify_root_dir(FP_PAM_DIR, 0077) == 0 &&
        verify_root_file(fp_store, 0077, 0) == 0) {
        int code = run_helper_fp(auth_user, fp_store, timeout_sec);
        if (code == 0) {
            syslog(LOG_INFO, "pam_cvfp: user %s authenticated via libfprint", auth_user);
            return PAM_SUCCESS;
        }
        if (code == 1) {
            return PAM_AUTH_ERR;
        }
    }

    return saw_explicit_fail ? PAM_AUTH_ERR : PAM_AUTHINFO_UNAVAIL;
}

PAM_EXTERN int
pam_sm_setcred(pam_handle_t *pamh, int flags, int argc, const char **argv)
{
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_SUCCESS;
}

PAM_EXTERN int
pam_sm_acct_mgmt(pam_handle_t *pamh, int flags, int argc, const char **argv)
{
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_SUCCESS;
}
