#include <pwd.h>
#include <security/pam_appl.h>
#include <security/pam_modules.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <syslog.h>
#include <unistd.h>

#define PAM_SM_AUTH

static const char *resolve_console_user(void) {
    static char buf[256];
    struct stat st;
    if (stat("/dev/console", &st) == 0) {
        struct passwd *pw = getpwuid(st.st_uid);
        if (pw && pw->pw_name && strcmp(pw->pw_name, "root") != 0) {
            snprintf(buf, sizeof(buf), "%s", pw->pw_name);
            return buf;
        }
    }
    return NULL;
}

PAM_EXTERN int pam_sm_authenticate(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)flags;
    (void)argc;
    (void)argv;

    const char *user = NULL;
    int retval = pam_get_user(pamh, &user, NULL);
    if (retval != PAM_SUCCESS || user == NULL || strlen(user) == 0) {
        return PAM_AUTH_ERR;
    }

    const char *auth_user = user;
    if (strcmp(user, "root") == 0) {
        const char *sudo_user = getenv("SUDO_USER");
        if (sudo_user && strlen(sudo_user) > 0 && strcmp(sudo_user, "root") != 0) {
            auth_user = sudo_user;
        } else {
            const char *console_user = resolve_console_user();
            if (console_user && strlen(console_user) > 0) {
                auth_user = console_user;
            } else {
                const char *login = getlogin();
                if (login && strlen(login) > 0 && strcmp(login, "root") != 0) {
                    auth_user = login;
                }
            }
        }
    }

    struct passwd *pw = getpwnam(auth_user);
    char user_home_python[1024] = {0};
    char user_home_venv[1024] = {0};
    char user_home_script[1024] = {0};
    if (pw && pw->pw_dir) {
        snprintf(user_home_python, sizeof(user_home_python), "%s/.macfaceid/python/bin/python3", pw->pw_dir);
        snprintf(user_home_venv, sizeof(user_home_venv), "%s/.macfaceid/venv/bin/python3", pw->pw_dir);
        snprintf(user_home_script, sizeof(user_home_script), "%s/.macfaceid/verify_face.py", pw->pw_dir);
    }

    const char *python_candidates[] = {
        user_home_python[0] ? user_home_python : NULL,
        user_home_venv[0] ? user_home_venv : NULL,
        "/Applications/Glance.app/Contents/Resources/MacFaceID/python/bin/python3",
        "/Applications/Glance.app/Contents/Resources/MacFaceID/python_x86/bin/python3",
        "/Applications/Glance.app/Contents/Resources/MacFaceID/python_arm64/bin/python3",
        "/opt/homebrew/bin/python3",
        "/usr/local/bin/python3",
        NULL
    };

    const char *python_path = NULL;
    for (int i = 0; python_candidates[i] != NULL; i++) {
        if (access(python_candidates[i], X_OK) == 0) {
            python_path = python_candidates[i];
            break;
        }
    }
    if (!python_path) {
        syslog(LOG_ERR, "pam_face: no suitable python interpreter found");
        return PAM_AUTHINFO_UNAVAIL;
    }

    const char *script_candidates[] = {
        user_home_script[0] ? user_home_script : NULL,
        "/Applications/Glance.app/Contents/Resources/MacFaceID/verify_face.py",
        NULL
    };

    const char *script_path = NULL;
    for (int i = 0; script_candidates[i] != NULL; i++) {
        if (access(script_candidates[i], R_OK) == 0) {
            script_path = script_candidates[i];
            break;
        }
    }
    if (!script_path) {
        syslog(LOG_ERR, "pam_face: verify_face.py script not found");
        return PAM_AUTHINFO_UNAVAIL;
    }

    pid_t pid = fork();
    if (pid < 0) {
        syslog(LOG_ERR, "pam_face: fork failed");
        return PAM_AUTH_ERR;
    } else if (pid == 0) {
        if (pw && pw->pw_dir) {
            setenv("HOME", pw->pw_dir, 1);
        }
        setenv("SUDO_USER", auth_user, 1);
        setenv("PYTHONDONTWRITEBYTECODE", "1", 1);
        execl(python_path, python_path, "-B", script_path, auth_user, NULL);
        syslog(LOG_ERR, "pam_face: execl failed (%s)", python_path);
        _exit(1);
    } else {
        int status = 0;
        waitpid(pid, &status, 0);
        if (WIFEXITED(status)) {
            int exit_status = WEXITSTATUS(status);
            if (exit_status == 0) {
                syslog(LOG_INFO, "pam_face: user %s authenticated via face", auth_user);
                return PAM_SUCCESS;
            } else if (exit_status == 2) {
                return PAM_AUTHINFO_UNAVAIL;
            }
        }
    }

    return PAM_AUTH_ERR;
}

PAM_EXTERN int pam_sm_setcred(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_SUCCESS;
}

PAM_EXTERN int pam_sm_acct_mgmt(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_SUCCESS;
}
