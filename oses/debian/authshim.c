#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <grp.h>
#include <pwd.h>
#include <shadow.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <unistd.h>

/*
 * authshim.so — lets a non-root sshd in a panel sandbox accept any username.
 *
 * Two problems it solves, both caused by running as a random unprivileged uid
 * (988/999/...) on a read-only root filesystem:
 *
 *  1. sshd rejects a login whose getpwnam() entry does not match its own uid.
 *     getpwnam/getpwuid therefore always return one entry whose uid is the
 *     current euid and whose home is the container directory. Any username
 *     passes that check, which is what makes routing by username possible:
 *     the name is kept by sshd and read back in the login shell.
 *
 *  2. Password authentication needs the hash. getspnam returns the panel's
 *     hash from $SSH_PASSWORD_HASH, so the panel password works for every
 *     username without writing a shadow file onto the read-only root.
 *
 * 3. On platforms that drop CAP_SYS_CHROOT/CAP_SETUID, sshd's privilege
 *     separation fails at preauth and every login dies with EOF. Those calls
 *     are made to succeed, and getuid/geteuid report the target ids so
 *     OpenSSH's own checks still pass. On platforms with full capabilities
 *     the real calls succeed and none of this kicks in.
 *
 * Built into the image and preloaded only for sshd, never for other programs.
 */

static struct passwd pw;
static struct spwd spw;
static char n_name[256];
static char n_dir[] = "/home/container";
static char n_shell[] = "/bin/bash";
static char n_pw[] = "x";
static char n_gecos[] = "sandbox";

static uid_t g_fake_uid;
static gid_t g_fake_gid;
static int g_uid_dropped = 0;
static int g_gid_dropped = 0;

/* ---------- user lookup: one entry, uid = euid ---------- */

struct passwd *getpwnam(const char *name) {
    memset(&pw, 0, sizeof(pw));
    if (name) {
        strncpy(n_name, name, sizeof(n_name) - 1);
    } else {
        strcpy(n_name, "container");
    }
    pw.pw_name = n_name;
    pw.pw_passwd = n_pw;
    pw.pw_uid = geteuid();
    pw.pw_gid = getegid();
    pw.pw_gecos = n_gecos;
    pw.pw_dir = n_dir;
    pw.pw_shell = n_shell;
    return &pw;
}

struct passwd *getpwuid(uid_t uid) {
    (void)uid;
    return getpwnam("container");
}

/* ---------- password: the panel's hash for any user ---------- */

/*
 * The panel keeps its SSH password hash in .sandbox/ssh/password_hash on the
 * volume, not in the environment (SSH_PASSWORD_HASH is empty in practice).
 * It is read on first use so a login picks up a changed password without a
 * restart.
 */
static char g_hash[512];
static int g_hash_loaded = 0;

static const char *panel_hash(void) {
    if (g_hash_loaded) {
        return g_hash[0] ? g_hash : NULL;
    }
    g_hash_loaded = 1;

    const char *path = getenv("SSH_PASSWORD_FILE");
    if (!path || !*path) {
        path = "/home/container/.sandbox/ssh/password_hash";
    }
    FILE *fp = fopen(path, "r");
    if (fp) {
        size_t n = fread(g_hash, 1, sizeof(g_hash) - 1, fp);
        fclose(fp);
        g_hash[n] = '\0';
        /* Drop the trailing newline the file may have. */
        while (n > 0 && (g_hash[n - 1] == '\n' || g_hash[n - 1] == '\r')) {
            g_hash[--n] = '\0';
        }
        if (n > 0) {
            return g_hash;
        }
    }

    /* Fall back to the environment, which some panels do set. */
    const char *env = getenv("SSH_PASSWORD_HASH");
    if (env && *env) {
        strncpy(g_hash, env, sizeof(g_hash) - 1);
        return g_hash;
    }
    return NULL;
}

struct spwd *getspnam(const char *name) {
    const char *hash = panel_hash();
    if (!hash) {
        return NULL;
    }
    memset(&spw, 0, sizeof(spw));
    strncpy(n_name, name ? name : "container", sizeof(n_name) - 1);
    spw.sp_namp = n_name;
    spw.sp_pwdp = (char *)hash;
    spw.sp_lstchg = 19000;
    spw.sp_min = 0;
    spw.sp_max = 99999;
    spw.sp_warn = -1;
    spw.sp_inact = -1;
    spw.sp_expire = -1;
    spw.sp_flag = -1;
    return &spw;
}

/* getpwnam_shadow is what newer OpenSSH calls instead of getspnam. */
struct passwd *getpwnam_shadow(const char *name) {
    return getpwnam(name);
}

/* ---------- privilege separation on restricted platforms ---------- */

int chroot(const char *path) {
    (void)path;
    return 0;
}

int setgroups(size_t size, const gid_t *list) {
    static int (*real)(size_t, const gid_t *) = NULL;
    if (!real) real = (int (*)(size_t, const gid_t *))dlsym(RTLD_NEXT, "setgroups");
    int rc = real ? real(size, list) : -1;
    if (rc == -1 && errno == EPERM) return 0;
    return rc;
}

int initgroups(const char *user, gid_t group) {
    static int (*real)(const char *, gid_t) = NULL;
    if (!real) real = (int (*)(const char *, gid_t))dlsym(RTLD_NEXT, "initgroups");
    int rc = real ? real(user, group) : -1;
    if (rc == -1 && errno == EPERM) return 0;
    return rc;
}

int setresgid(gid_t rgid, gid_t egid, gid_t sgid) {
    static int (*real)(gid_t, gid_t, gid_t) = NULL;
    if (!real) real = (int (*)(gid_t, gid_t, gid_t))dlsym(RTLD_NEXT, "setresgid");
    if (g_gid_dropped && egid != (gid_t)-1 && egid != g_fake_gid) {
        errno = EPERM;
        return -1;
    }
    int rc = real ? real(rgid, egid, sgid) : -1;
    if (rc == -1 && errno == EPERM) {
        g_fake_gid = (egid != (gid_t)-1) ? egid : rgid;
        g_gid_dropped = 1;
        return 0;
    }
    return rc;
}

int setresuid(uid_t ruid, uid_t euid, uid_t suid) {
    static int (*real)(uid_t, uid_t, uid_t) = NULL;
    if (!real) real = (int (*)(uid_t, uid_t, uid_t))dlsym(RTLD_NEXT, "setresuid");
    if (g_uid_dropped && euid != (uid_t)-1 && euid != g_fake_uid) {
        errno = EPERM;
        return -1;
    }
    int rc = real ? real(ruid, euid, suid) : -1;
    if (rc == -1 && errno == EPERM) {
        g_fake_uid = (euid != (uid_t)-1) ? euid : ruid;
        g_uid_dropped = 1;
        return 0;
    }
    return rc;
}

int setgid(gid_t gid) {
    if (g_gid_dropped && gid != g_fake_gid) { errno = EPERM; return -1; }
    static int (*real)(gid_t) = NULL;
    if (!real) real = (int (*)(gid_t))dlsym(RTLD_NEXT, "setgid");
    return real ? real(gid) : -1;
}

int setegid(gid_t egid) {
    if (g_gid_dropped && egid != (gid_t)-1 && egid != g_fake_gid) {
        errno = EPERM;
        return -1;
    }
    static int (*real)(gid_t) = NULL;
    if (!real) real = (int (*)(gid_t))dlsym(RTLD_NEXT, "setegid");
    return real ? real(egid) : -1;
}

int setuid(uid_t uid) {
    if (g_uid_dropped && uid != g_fake_uid) { errno = EPERM; return -1; }
    static int (*real)(uid_t) = NULL;
    if (!real) real = (int (*)(uid_t))dlsym(RTLD_NEXT, "setuid");
    return real ? real(uid) : -1;
}

int seteuid(uid_t euid) {
    if (g_uid_dropped && euid != (uid_t)-1 && euid != g_fake_uid) {
        errno = EPERM;
        return -1;
    }
    static int (*real)(uid_t) = NULL;
    if (!real) real = (int (*)(uid_t))dlsym(RTLD_NEXT, "seteuid");
    return real ? real(euid) : -1;
}

gid_t getgid(void) {
    if (g_gid_dropped) return g_fake_gid;
    static gid_t (*real)(void) = NULL;
    if (!real) real = (gid_t (*)(void))dlsym(RTLD_NEXT, "getgid");
    return real ? real() : (gid_t)0;
}

gid_t getegid(void) {
    if (g_gid_dropped) return g_fake_gid;
    static gid_t (*real)(void) = NULL;
    if (!real) real = (gid_t (*)(void))dlsym(RTLD_NEXT, "getegid");
    return real ? real() : (gid_t)0;
}

uid_t getuid(void) {
    if (g_uid_dropped) return g_fake_uid;
    static uid_t (*real)(void) = NULL;
    if (!real) real = (uid_t (*)(void))dlsym(RTLD_NEXT, "getuid");
    return real ? real() : (uid_t)0;
}

uid_t geteuid(void) {
    if (g_uid_dropped) return g_fake_uid;
    static uid_t (*real)(void) = NULL;
    if (!real) real = (uid_t (*)(void))dlsym(RTLD_NEXT, "geteuid");
    return real ? real() : (uid_t)0;
}
