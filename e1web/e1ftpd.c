/*
 * e1ftpd - minimal anonymous read-write FTP server for the E1 (aarch64).
 *
 * Built for the launcher's page-2 FTP button.  Deliberately small: it only
 * speaks enough FTP for curl/busybox clients - anonymous login, passive
 * (PASV/EPSV) and active (PORT) data channels, LIST/NLST, RETR, STOR, APPE,
 * DELE, SIZE, MDTM, MKD, RMD, RNFR/RNTO, TYPE, CWD, PWD, FEAT, QUIT.
 *
 *   e1ftpd -l <bind-ip> -p <port> -r <root-dir> [-R] [-v]
 *
 * -R makes it read-only (STOR/APPE/DELE/MKD/RMD/RNTO answer 550).
 * The process stays in the foreground; ftpctl.sh wraps it with setsid and a
 * pid file.  Root dir is chroot()ed per session when running as root.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#define CTRL_TIMEOUT_MS 300000
#define DATA_TIMEOUT_MS 20000
#define MAX_LINE 2048

static int g_readonly;
static int g_verbose;
static unsigned long g_tmp_seq;
static char g_deny_root[PATH_MAX];   /* <root>/e1-linux/e1web, resolved */
static char g_root_real[PATH_MAX];   /* non-root containment root */

static void logmsg(const char *fmt, ...)
{
    va_list ap;
    if (!g_verbose)
        return;
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    fflush(stderr);
}

struct sess {
    int ctrl;
    int data_listen;
    int data_fd;
    int have_user;
    int logged_in;
    int pasv;
    int rest;
    char rn_from[1024];
    char peer[64];
};

static ssize_t write_all(int fd, const void *buf, size_t len)
{
    const char *p = buf;
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, p + off, len - off);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        off += (size_t)n;
    }
    return (ssize_t)off;
}

static void reply(int fd, const char *fmt, ...)
{
    char buf[1024];
    va_list ap;
    int n;
    va_start(ap, fmt);
    n = vsnprintf(buf, sizeof(buf) - 2, fmt, ap);
    va_end(ap);
    if (n < 0)
        return;
    if (n > (int)sizeof(buf) - 3)
        n = (int)sizeof(buf) - 3;
    buf[n++] = '\r';
    buf[n++] = '\n';
    write_all(fd, buf, (size_t)n);
}

/* Read one CRLF-terminated command line.  Returns length, 0 on EOF. */
static int read_line(int fd, char *out, int cap)
{
    int len = 0;
    for (;;) {
        struct pollfd p = { .fd = fd, .events = POLLIN };
        char c;
        int pr = poll(&p, 1, CTRL_TIMEOUT_MS);
        if (pr <= 0)
            return 0;
        ssize_t n = read(fd, &c, 1);
        if (n <= 0)
            return 0;
        if (c == '\n')
            break;
        if (c == '\r')
            continue;
        if (len < cap - 1)
            out[len++] = c;
    }
    out[len] = 0;
    return len;
}

static int tcp_listen(const char *ip, int port, int len_only)
{
    int fd;
    struct sockaddr_in sa;
    int one = 1;
    fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0)
        return -1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    sa.sin_port = htons((unsigned short)port);
    if (ip && *ip && inet_pton(AF_INET, ip, &sa.sin_addr) != 1) {
        close(fd);
        return -2;
    }
    if (bind(fd, (struct sockaddr *)&sa, sizeof(sa)) < 0) {
        close(fd);
        return -3;
    }
    if (len_only) {
        close(fd);
        return 0;
    }
    if (listen(fd, 8) < 0) {
        close(fd);
        return -4;
    }
    return fd;
}

static int open_pasv(struct sess *s)
{
    struct sockaddr_in lsa;
    socklen_t sl = sizeof(lsa);
    int fd;
    int port;
    char ip[32];

    if (s->data_listen >= 0) {
        close(s->data_listen);
        s->data_listen = -1;
    }
    if (getsockname(s->ctrl, (struct sockaddr *)&lsa, &sl) < 0)
        return -1;
    fd = tcp_listen(inet_ntoa(lsa.sin_addr), 0, 0);
    if (fd < 0)
        return -1;
    if (getsockname(fd, (struct sockaddr *)&lsa, &sl) < 0) {
        close(fd);
        return -1;
    }
    port = ntohs(lsa.sin_port);
    s->data_listen = fd;
    s->pasv = 1;
    inet_ntop(AF_INET, &lsa.sin_addr, ip, sizeof(ip));
    {
        unsigned int a, b, c, d;
        if (sscanf(ip, "%u.%u.%u.%u", &a, &b, &c, &d) == 4)
            reply(s->ctrl, "227 Entering Passive Mode (%u,%u,%u,%u,%d,%d)",
                  a, b, c, d, port / 256, port % 256);
        else
            return -1;
    }
    (void)ip;
    return 0;
}

static int ensure_data(struct sess *s)
{
    if (s->data_listen >= 0) {
        struct pollfd p = { .fd = s->data_listen, .events = POLLIN };
        int pr = poll(&p, 1, DATA_TIMEOUT_MS);
        int fd;
        struct sockaddr_in from;
        socklen_t fl = sizeof(from);
        char fip[32];
        if (pr <= 0)
            return -1;
        fd = accept(s->data_listen, (struct sockaddr *)&from, &fl);
        if (fd < 0)
            return -1;
        /* Bind passive data channel to the control connection's peer IP. */
        if (!inet_ntop(AF_INET, &from.sin_addr, fip, sizeof(fip)) ||
            strcmp(fip, s->peer)) {
            close(fd);
            return -1;
        }
        close(s->data_listen);
        s->data_listen = -1;
        s->data_fd = fd;
        return 0;
    }
    if (s->data_fd >= 0)
        return 0;
    return -1;
}

static void close_data(struct sess *s)
{
    if (s->data_fd >= 0) {
        close(s->data_fd);
        s->data_fd = -1;
    }
    if (s->data_listen >= 0) {
        close(s->data_listen);
        s->data_listen = -1;
    }
    s->pasv = 0;
}

/* ---- LIST helpers ------------------------------------------------------ */

/* buf must hold 11 bytes: type + rwxrwxrwx + NUL */
static const char *mode_str(mode_t m, char *buf)
{
    static const char *rwx = "rwxrwxrwx";
    int i;
    char t = '-';
    if (S_ISDIR(m)) t = 'd';
    else if (S_ISLNK(m)) t = 'l';
    else if (S_ISCHR(m)) t = 'c';
    else if (S_ISBLK(m)) t = 'b';
    else if (S_ISFIFO(m)) t = 'p';
    else if (S_ISSOCK(m)) t = 's';
    buf[0] = t;
    for (i = 0; i < 9; i++)
        buf[1 + i] = (m & (1 << (8 - i))) ? rwx[i] : '-';
    buf[10] = 0;
    return buf;
}

/* e1web holds the launcher control token.  When the FTP root is /mnt/sdcard
 * that subtree becomes reachable to anonymous users, so it is refused in
 * every command.  Paths are resolved first (symlinks included) so a link or
 * ".." cannot slip past the name check. */
static int is_denied(const char *path)
{
    static const char deny[] = "/e1-linux/e1web";
    const size_t dl = sizeof(deny) - 1;
    char full[PATH_MAX], real[PATH_MAX];

    if (!path || !*path) return 0;
    if (path[0] == '/') {
        snprintf(full, sizeof(full), "%s", path);
    } else {
        char cw[PATH_MAX];
        if (!getcwd(cw, sizeof(cw))) return 0;
        snprintf(full, sizeof(full), "%s/%s", cw, path);
    }
    if (!realpath(full, real)) {
        /* STOR/MKD target does not exist yet: resolve its parent instead. */
        char parent[PATH_MAX], pr[PATH_MAX];
        char *slash = strrchr(full, '/');
        const char *base;
        if (!slash) return 1;
        base = slash + 1;
        *slash = 0;
        snprintf(parent, sizeof(parent), "%s", full[0] ? full : "/");
        if (!realpath(parent, pr)) return 1;
        if (snprintf(real, sizeof(real), "%s/%s", pr, base) >= (int)sizeof(real))
            return 1;
    }
    if (geteuid() != 0 && g_root_real[0]) {
        /* Without chroot every path must resolve inside the declared root. */
        size_t rl = strlen(g_root_real);
        if (rl > 1 &&
            (strncmp(real, g_root_real, rl) != 0 ||
             (real[rl] != 0 && real[rl] != '/')))
            return 1;
    }
    return (!strncmp(real, deny, dl) && (real[dl] == 0 || real[dl] == '/')) ||
           (g_deny_root[0] &&
            !strncmp(real, g_deny_root, strlen(g_deny_root)) &&
            (real[strlen(g_deny_root)] == 0 || real[strlen(g_deny_root)] == '/'));
}

static int copy_fd(int src, int dst)
{
    char buf[4096];
    for (;;) {
        ssize_t n = read(src, buf, sizeof(buf));
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return 0;
        if (write_all(dst, buf, (size_t)n) < 0) return -1;
    }
}

static int send_list(struct sess *s, const char *arg, int names_only)
{
    char path[1024];
    DIR *d;
    struct dirent *de;
    char line[1400];
    int total = 0;
    int list_err = 0;

    if (arg && *arg) {
        /* Skip option tokens like "-a" / "-la"; keep the rest as the path. */
        const char *p = arg;
        while (*p) {
            while (*p == ' ')
                p++;
            if (*p == '-') {
                while (*p && *p != ' ')
                    p++;
                continue;
            }
            break;
        }
        snprintf(path, sizeof(path), "%s", *p ? p : ".");
    } else {
        snprintf(path, sizeof(path), ".");
    }
    if (is_denied(path)) {
        reply(s->ctrl, "550 Access denied");
        return -1;
    }
    d = opendir(path);
    if (!d) {
        reply(s->ctrl, "550 Failed to open directory");
        return -1;
    }
    if (!names_only)
        reply(s->ctrl, "150 Here comes the directory listing");
    else
        reply(s->ctrl, "150 Here comes the directory listing");
    while ((de = readdir(d)) != NULL) {
        struct stat st;
        char full[1500];
        char mbuf[12];
        struct tm tm;
        char tbuf[32];
        if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, ".."))
            continue;
        snprintf(full, sizeof(full), "%s/%s", path, de->d_name);
        if (lstat(full, &st) < 0)
            continue;
        total++;
        if (names_only) {
            int n = snprintf(line, sizeof(line), "%s\r\n", de->d_name);
            if (n < 0 || write_all(s->data_fd, line, (size_t)n) < 0) { list_err = 1; break; }
        } else {
            localtime_r(&st.st_mtime, &tm);
            strftime(tbuf, sizeof(tbuf), "%b %e %H:%M", &tm);
            {
                int n = snprintf(line, sizeof(line),
                    "%s %3d root root %12lld %s %s\r\n",
                    mode_str(st.st_mode, mbuf), 1,
                    (long long)st.st_size, tbuf, de->d_name);
                if (n < 0 || write_all(s->data_fd, line, (size_t)n) < 0) { list_err = 1; break; }
            }
        }
    }
    closedir(d);
    close_data(s);
    if (list_err)
        reply(s->ctrl, "426 Transfer aborted; directory write failed");
    else
        reply(s->ctrl, "226 Directory send OK (%d entries)", total);
    return list_err ? -1 : 0;
}

/* ---- file transfers ---------------------------------------------------- */

static int send_file(struct sess *s, const char *path)
{
    int fd = open(path, O_RDONLY);
    char buf[4096];
    int ioerr = 0;
    if (fd < 0) {
        reply(s->ctrl, "550 Failed to open file");
        return -1;
    }
    reply(s->ctrl, "150 Opening BINARY mode data connection");
    if (s->rest > 0) {
        if (lseek(fd, s->rest, SEEK_SET) < 0) {
            close(fd);
            close_data(s);
            reply(s->ctrl, "550 Cannot seek");
            return -1;
        }
    }
    s->rest = 0;
    for (;;) {
        ssize_t n = read(fd, buf, sizeof(buf));
        if (n < 0) {
            if (errno == EINTR) continue;
            ioerr = 1;
            break;
        }
        if (n == 0)
            break;
        if (write_all(s->data_fd, buf, (size_t)n) < 0) {
            ioerr = 2;
            break;
        }
    }
    close(fd);
    close_data(s);
    if (ioerr == 2)
        reply(s->ctrl, "426 Transfer aborted; data connection write failed");
    else if (ioerr == 1)
        reply(s->ctrl, "451 Local read error");
    else
        reply(s->ctrl, "226 Transfer complete");
    return ioerr ? -1 : 0;
}

static int recv_file(struct sess *s, const char *path, int append)
{
    char tmp[4096], buf[4096];
    int fd = -1, src_fd = -1, err = 0;
    struct stat st;
    int existed = (stat(path, &st) == 0 && S_ISREG(st.st_mode));
    if (g_readonly) {
        reply(s->ctrl, "550 Read-only server");
        return -1;
    }
    if (append && existed) {
        if (stat(path, &st) < 0 || st.st_size > 256 * 1024 * 1024) {
            reply(s->ctrl, "550 Cannot append file");
            return -1;
        }
    }
    snprintf(tmp, sizeof(tmp), "%s.e1ftpd.%ld.%lu", path, (long)getpid(), ++g_tmp_seq);
    fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, 0666);
    if (fd < 0) {
        reply(s->ctrl, "550 Cannot create file");
        return -1;
    }
    if (append && existed) {
        src_fd = open(path, O_RDONLY);
        if (src_fd < 0 || copy_fd(src_fd, fd) < 0) {
            err = 1;
            goto done;
        }
        close(src_fd);
        src_fd = -1;
    }
    if (existed)
        fchmod(fd, st.st_mode & 0777);
    reply(s->ctrl, "150 Ok to send data");
    for (;;) {
        struct pollfd p = { .fd = s->data_fd, .events = POLLIN };
        ssize_t n;
        int pr = poll(&p, 1, DATA_TIMEOUT_MS);
        if (pr == 0) { err = 2; break; }
        if (pr < 0) {
            if (errno == EINTR) continue;
            err = 1;
            break;
        }
        n = read(s->data_fd, buf, sizeof(buf));
        if (n < 0) {
            if (errno == EINTR) continue;
            err = 2;
            break;
        }
        if (n == 0)
            break;
        if (write_all(fd, buf, (size_t)n) < 0) {
            err = 1;
            break;
        }
    }
    if (close(fd) < 0) { fd = -1; err = 1; }
    fd = -1;
    if (!err && rename(tmp, path) < 0)
        err = 1;
done:
    if (src_fd >= 0) close(src_fd);
    if (fd >= 0) close(fd);
    if (err) unlink(tmp);
    close_data(s);
    if (err == 2)
        reply(s->ctrl, "426 Transfer aborted; data connection error or timeout");
    else if (err == 1)
        reply(s->ctrl, "451 Local file error");
    else
        reply(s->ctrl, "226 Transfer complete");
    return err ? -1 : 0;
}

static int size_of(const char *path, long long *out)
{
    struct stat st;
    if (stat(path, &st) < 0 || S_ISDIR(st.st_mode))
        return -1;
    *out = (long long)st.st_size;
    return 0;
}

/* ---- session ----------------------------------------------------------- */

static void handle_client(int ctrl, const char *root, const char *peer)
{
    struct sess s;
    char line[MAX_LINE];
    char cwd[1024];

    memset(&s, 0, sizeof(s));
    s.ctrl = ctrl;
    s.data_listen = -1;
    s.data_fd = -1;
    snprintf(s.peer, sizeof(s.peer), "%s", peer);

    if (geteuid() == 0) {
        if (chroot(root) < 0 || chdir("/") < 0) {
            reply(ctrl, "550 Cannot enter root directory");
            return;
        }
        snprintf(g_root_real, sizeof(g_root_real), "/");
    } else {
        if (chdir(root) < 0 || !getcwd(g_root_real, sizeof(g_root_real))) {
            reply(ctrl, "550 Cannot enter root directory");
            return;
        }
    }

    reply(ctrl, "220 e1ftpd ready");

    for (;;) {
        int n = read_line(ctrl, line, sizeof(line));
        char *sp;
        char *arg;
        if (n <= 0)
            break;
        sp = strchr(line, ' ');
        if (sp) {
            *sp = 0;
            arg = sp + 1;
            while (*arg == ' ')
                arg++;
        } else {
            arg = line + strlen(line);
        }
        {
            char *q;
            for (q = line; *q; q++)
                *q = (char)toupper((unsigned char)*q);
        }
        /* Uppercase only the command word: arguments keep their case. */
        if (sp) {
            char *q;
            for (q = line; *q; q++)
                *q = (char)toupper((unsigned char)*q);
        }
        if (!strcmp(line, "USER")) {
            s.have_user = 1;
            reply(ctrl, "331 Anonymous login ok, send any password");
        } else if (!strcmp(line, "PASS")) {
            if (!s.have_user) {
                reply(ctrl, "503 Login with USER first");
            } else {
                s.logged_in = 1;
                reply(ctrl, "230 Anonymous access granted");
            }
        } else if (!strcmp(line, "SYST")) {
            reply(ctrl, "215 UNIX Type: L8");
        } else if (!strcmp(line, "FEAT")) {
            static const char feat[] =
                "211-Features:\r\n"
                " EPSV\r\n PASV\r\n SIZE\r\n MDTM\r\n REST STREAM\r\n UTF8\r\n"
                "211 End\r\n";
            write_all(ctrl, feat, sizeof(feat) - 1);
        } else if (!strcmp(line, "OPTS")) {
            reply(ctrl, "200 OK");
        } else if (!strcmp(line, "TYPE")) {
            reply(ctrl, "200 Type set");
        } else if (!strcmp(line, "MODE") || !strcmp(line, "STRU")) {
            reply(ctrl, "200 OK");
        } else if (!strcmp(line, "NOOP")) {
            reply(ctrl, "200 OK");
        } else if (!strcmp(line, "QUIT")) {
            reply(ctrl, "221 Bye");
            break;
        } else if (!s.logged_in) {
            reply(ctrl, "530 Please login with USER and PASS");
        } else if (!strcmp(line, "PWD") || !strcmp(line, "XPWD")) {
            if (!getcwd(cwd, sizeof(cwd)))
                snprintf(cwd, sizeof(cwd), "/");
            reply(ctrl, "257 \"%s\" is the current directory", cwd);
        } else if (!strcmp(line, "CWD") || !strcmp(line, "CDUP") ||
                   !strcmp(line, "XCWD")) {
            const char *p = arg;
            if (!strcmp(line, "CDUP") || !strcmp(line, "XCWD"))
                p = "..";
            if (is_denied(p)) {
                reply(ctrl, "550 Access denied");
                continue;
            }
            if (chdir(*p ? p : "/") < 0)
                reply(ctrl, "550 Failed to change directory");
            else
                reply(ctrl, "250 Directory changed");
        } else if (!strcmp(line, "PASV")) {
            close_data(&s);
            if (open_pasv(&s) < 0)
                reply(ctrl, "425 Cannot open passive connection");
        } else if (!strcmp(line, "EPSV")) {
            struct sockaddr_in lsa;
            socklen_t sl = sizeof(lsa);
            char ip[32];
            int port;
            if (!strcasecmp(arg, "ALL")) {
                reply(ctrl, "200 EPSV ALL ok");
                continue;
            }
            close_data(&s);
            if (getsockname(ctrl, (struct sockaddr *)&lsa, &sl) < 0) {
                reply(ctrl, "425 Cannot open passive connection");
            } else {
                inet_ntop(AF_INET, &lsa.sin_addr, ip, sizeof(ip));
                {
                    int lfd = tcp_listen(ip, 0, 0);
                    if (lfd < 0 || getsockname(lfd, (struct sockaddr *)&lsa, &sl) < 0) {
                        if (lfd >= 0) close(lfd);
                        reply(ctrl, "425 Cannot open passive connection");
                    } else {
                        port = ntohs(lsa.sin_port);
                        s.data_listen = lfd;
                        s.pasv = 1;
                        reply(ctrl, "229 Entering Extended Passive Mode (|||%d|)", port);
                    }
                }
            }
        } else if (!strcmp(line, "PORT")) {
            unsigned int a, b, c, d, p1, p2;
            struct sockaddr_in sa;
            char dip[32];
            int dport;
            if (sscanf(arg, "%u,%u,%u,%u,%u,%u", &a, &b, &c, &d, &p1, &p2) != 6 ||
                a > 255 || b > 255 || c > 255 || d > 255 ||
                p1 > 255 || p2 > 255) {
                reply(ctrl, "501 Bad PORT syntax");
            } else {
                dport = (int)(p1 * 256 + p2);
                memset(&sa, 0, sizeof(sa));
                sa.sin_family = AF_INET;
                sa.sin_port = htons((unsigned short)dport);
                sa.sin_addr.s_addr = htonl((a << 24) | (b << 16) | (c << 8) | d);
                inet_ntop(AF_INET, &sa.sin_addr, dip, sizeof(dip));
                /* Active mode must connect back to the control peer on a high port. */
                if (dport < 1024 || strcmp(dip, s->peer)) {
                    reply(ctrl, "501 PORT peer mismatch");
                } else {
                    close_data(&s);
                    s.data_fd = socket(AF_INET, SOCK_STREAM, 0);
                    if (s.data_fd < 0 ||
                        connect(s.data_fd, (struct sockaddr *)&sa, sizeof(sa)) < 0) {
                        if (s.data_fd >= 0) close(s.data_fd);
                        s.data_fd = -1;
                        reply(ctrl, "425 Cannot open data connection");
                    } else {
                        reply(ctrl, "200 PORT command successful");
                    }
                }
            }
        } else if (!strcmp(line, "LIST") || !strcmp(line, "NLST")) {
            if (ensure_data(&s) < 0) {
                reply(ctrl, "425 Use PASV/EPSV or PORT first");
            } else {
                send_list(&s, arg, !strcmp(line, "NLST"));
            }
        } else if (!strcmp(line, "RETR")) {
            if (is_denied(arg)) {
                reply(ctrl, "550 Access denied");
            } else if (ensure_data(&s) < 0) {
                reply(ctrl, "425 Use PASV/EPSV or PORT first");
            } else {
                send_file(&s, arg);
            }
        } else if (!strcmp(line, "STOR") || !strcmp(line, "APPE")) {
            if (is_denied(arg)) {
                reply(ctrl, "550 Access denied");
            } else if (ensure_data(&s) < 0) {
                reply(ctrl, "425 Use PASV/EPSV or PORT first");
            } else {
                recv_file(&s, arg, !strcmp(line, "APPE"));
            }
        } else if (!strcmp(line, "DELE")) {
            if (is_denied(arg))
                reply(ctrl, "550 Access denied");
            else if (g_readonly)
                reply(ctrl, "550 Read-only server");
            else if (unlink(arg) < 0)
                reply(ctrl, "550 Delete failed");
            else
                reply(ctrl, "250 File deleted");
        } else if (!strcmp(line, "SIZE")) {
            long long sz;
            if (is_denied(arg))
                reply(ctrl, "550 Access denied");
            else if (size_of(arg, &sz) < 0)
                reply(ctrl, "550 No such file");
            else
                reply(ctrl, "213 %lld", sz);
        } else if (!strcmp(line, "MDTM")) {
            struct stat st;
            struct tm tm;
            char tb[24];
            if (is_denied(arg)) {
                reply(ctrl, "550 Access denied");
            } else if (stat(arg, &st) < 0) {
                reply(ctrl, "550 No such file");
            } else {
                gmtime_r(&st.st_mtime, &tm);
                strftime(tb, sizeof(tb), "%Y%m%d%H%M%S", &tm);
                reply(ctrl, "213 %s", tb);
            }
        } else if (!strcmp(line, "SITE") || !strcmp(line, "CHMOD")) {
            reply(ctrl, "502 Not implemented");
        } else if (!strcmp(line, "REST")) {
            s.rest = atoi(arg);
            reply(ctrl, "350 Restarting at %d", s.rest);
        } else if (!strcmp(line, "MKD") || !strcmp(line, "XMKD")) {
            if (is_denied(arg))
                reply(ctrl, "550 Access denied");
            else if (g_readonly)
                reply(ctrl, "550 Read-only server");
            else if (mkdir(arg, 0777) < 0)
                reply(ctrl, "550 Cannot create directory");
            else
                reply(ctrl, "257 \"%s\" created", arg);
        } else if (!strcmp(line, "RMD") || !strcmp(line, "XRMD")) {
            if (is_denied(arg))
                reply(ctrl, "550 Access denied");
            else if (g_readonly)
                reply(ctrl, "550 Read-only server");
            else if (rmdir(arg) < 0)
                reply(ctrl, "550 Cannot remove directory");
            else
                reply(ctrl, "250 Directory removed");
        } else if (!strcmp(line, "RNFR")) {
            if (is_denied(arg))
                reply(ctrl, "550 Access denied");
            else if (stat(arg, &(struct stat){0}) < 0)
                reply(ctrl, "550 No such file");
            else {
                snprintf(s.rn_from, sizeof(s.rn_from), "%s", arg);
                reply(ctrl, "350 Ready for destination name");
            }
        } else if (!strcmp(line, "RNTO")) {
            if (is_denied(arg) || (s.rn_from[0] && is_denied(s.rn_from)))
                reply(ctrl, "550 Access denied");
            else if (g_readonly)
                reply(ctrl, "550 Read-only server");
            else if (!s.rn_from[0])
                reply(ctrl, "503 RNFR required first");
            else if (rename(s.rn_from, arg) < 0)
                reply(ctrl, "550 Rename failed");
            else {
                s.rn_from[0] = 0;
                reply(ctrl, "250 Renamed");
            }
        } else if (!strcmp(line, "ABOR")) {
            close_data(&s);
            reply(ctrl, "226 Abort successful");
        } else if (!strcmp(line, "STAT")) {
            reply(ctrl, "211 e1ftpd status ok");
        } else {
            reply(ctrl, "502 Command not implemented");
        }
    }
    close_data(&s);
    close(ctrl);
}

static void usage(void)
{
    fprintf(stderr, "usage: e1ftpd -l IP -p PORT -r ROOT [-R] [-v]\n");
    exit(2);
}

int main(int argc, char **argv)
{
    const char *ip = NULL;
    const char *root = NULL;
    int port = 2121;
    int opt;
    int lfd;

    while ((opt = getopt(argc, argv, "l:p:r:Rv")) != -1) {
        switch (opt) {
        case 'l': ip = optarg; break;
        case 'p': port = atoi(optarg); break;
        case 'r': root = optarg; break;
        case 'R': g_readonly = 1; break;
        case 'v': g_verbose = 1; break;
        default: usage();
        }
    }
    if (!root || port <= 0 || port > 65535 || !ip)
        usage();

    {
        char rr[PATH_MAX];
        const char *base = realpath(root, rr) ? rr : root;
        size_t n = strlen(base);
        while (n > 1 && base[n - 1] == '/') n--;
        snprintf(g_deny_root, sizeof(g_deny_root),
                 "%.*s/e1-linux/e1web", (int)n, base);
    }

    signal(SIGPIPE, SIG_IGN);
    signal(SIGCHLD, SIG_IGN);

    lfd = tcp_listen(ip, port, 0);
    if (lfd < 0) {
        fprintf(stderr, "e1ftpd: cannot listen on %s:%d (%d)\n", ip, port, lfd);
        return 1;
    }
    logmsg("e1ftpd: listening on %s:%d root=%s ro=%d", ip, port, root, g_readonly);

    for (;;) {
        struct sockaddr_in peer;
        socklen_t pl = sizeof(peer);
        char pbuf[32];
        int c = accept(lfd, (struct sockaddr *)&peer, &pl);
        if (c < 0) {
            if (errno == EINTR)
                continue;
            continue;
        }
        inet_ntop(AF_INET, &peer.sin_addr, pbuf, sizeof(pbuf));
        if (fork() == 0) {
            close(lfd);
            handle_client(c, root, pbuf);
            _exit(0);
        }
        close(c);
    }
}
