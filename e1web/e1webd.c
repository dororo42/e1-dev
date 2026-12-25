/*
 * e1webd - minimal anonymous WebDAV (class 1) server for the E1 (aarch64).
 *
 * Built for the launcher's page-2 WebDAV button, following the same "small
 * static C server" pattern as e1ftpd.c.  It speaks enough WebDAV for curl,
 * cadaver, davfs2 and browser/OS file clients:
 *
 *   OPTIONS, PROPFIND (Depth 0/1), GET, HEAD, PUT, DELETE, MKCOL, COPY, MOVE.
 *
 * LOCK/UNLOCK/PROPPATCH are not implemented (501); the server advertises
 * DAV class 1 only.  Anonymous: no token, no password.
 *
 *   e1webd -l <bind-ip> -p <port> -r <root-dir> [-R] [-v]
 *
 * -R makes it read-only (PUT/DELETE/MKCOL/COPY/MOVE answer 403).  The process
 * stays in the foreground; webdavctl.sh wraps it with setsid and a pid file.
 * Root dir is chroot()ed per session when running as root, and the
 * e1-linux/e1web subtree (which holds the launcher token) is always refused.
 *
 * Build (static, no runtime deps, same as e1ftpd):
 *   aarch64-linux-gnu-gcc -static -O2 -o e1webd e1webd.c        # device
 *   gcc -O2 -o e1webd.x86 e1webd.c                              # host test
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

#define REQ_TIMEOUT_MS 60000
#define MAX_LINE 8192
#define MAX_PATH_LEN 4096
#define IO_CHUNK 65536
#define MAX_DIR_ENTRIES 20000
#define MAX_DIR_BYTES (8u * 1024u * 1024u)
#define MAX_DIR_SECONDS 15

static int g_readonly;
static int g_verbose;
static unsigned long g_put_seq;
static unsigned long g_dir_seq;
static char g_root[PATH_MAX];   /* resolved absolute root (pre-chroot) */
static char g_deny[PATH_MAX];   /* g_root + "/e1-linux/e1web" */
static char g_cwd[PATH_MAX];    /* effective base after chroot/chdir */

static void send_headers(int fd, int code, const char *status,
                         const char *ctype, long long clen, const char *extra);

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
        if (n == 0)
            return -1;
        off += (size_t)n;
    }
    return (ssize_t)off;
}

static int tcp_listen(const char *ip, int port)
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
    if (listen(fd, 16) < 0) {
        close(fd);
        return -4;
    }
    return fd;
}

/* Read one LF-terminated line (CR ignored).  Returns length, 0 on EOF/timeout,
 * -1 when the line exceeds cap-1 (caller must reject, never route a prefix). */
static int read_line(int fd, char *out, int cap)
{
    int len = 0;
    for (;;) {
        struct pollfd p = { .fd = fd, .events = POLLIN };
        char c;
        int pr = poll(&p, 1, REQ_TIMEOUT_MS);
        if (pr <= 0)
            return 0;
        ssize_t n = read(fd, &c, 1);
        if (n <= 0)
            return 0;
        if (c == '\n')
            break;
        if (c == '\r')
            continue;
        if (len >= cap - 1)
            return -1;
        out[len++] = c;
    }
    out[len] = 0;
    return len;
}

/* ---- bounded directory stream (XML/HTML bodies on disk, O(1) RAM) ------ */
/* oom: 0 ok, 1 I/O error, 2 cap/deadline exceeded */
struct buf {
    int fd;
    char path[128];
    size_t len;
    int oom;
};

static void buf_init(struct buf *b)
{
    b->fd = -1;
    b->path[0] = 0;
    b->len = 0;
    b->oom = 0;
    char tmp[128];
    for (;;) {
        /* Relative to the chroot/chdir root: "/tmp" would be resolved inside
         * the chroot (/mnt/sdcard/tmp), which does not exist on the E1. */
        snprintf(tmp, sizeof(tmp), ".e1webd.dir.%ld.%lu",
                 (long)getpid(), ++g_dir_seq);
        int fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, 0600);
        if (fd >= 0) {
            b->fd = fd;
            snprintf(b->path, sizeof(b->path), "%s", tmp);
            return;
        }
        if (errno != EEXIST) {
            b->oom = 1;
            return;
        }
    }
}

static void buf_free(struct buf *b)
{
    if (b->fd >= 0)
        close(b->fd);
    if (b->path[0])
        unlink(b->path);
    b->fd = -1;
    b->path[0] = 0;
    b->len = 0;
}

static void buf_append(struct buf *b, const char *s, size_t n)
{
    if (b->oom || b->fd < 0)
        return;
    if (n > MAX_DIR_BYTES - b->len) {
        b->oom = 2;
        return;
    }
    if (write_all(b->fd, s, n) < 0) {
        b->oom = 1;
        return;
    }
    b->len += n;
}

static int dir_budget_ok(struct buf *b, int *entries, time_t deadline)
{
    if (++(*entries) > MAX_DIR_ENTRIES) {
        b->oom = 2;
        return 0;
    }
    if (((*entries) & 255) == 0 && time(NULL) > deadline) {
        b->oom = 2;
        return 0;
    }
    return 1;
}

static void buf_send(int fd, struct buf *b, int code,
                     const char *status, const char *ctype, const char *extra)
{
    send_headers(fd, code, status, ctype, (long long)b->len, extra);
    if (lseek(b->fd, 0, SEEK_SET) == 0) {
        char io[IO_CHUNK];
        ssize_t n;
        while ((n = read(b->fd, io, sizeof(io))) > 0) {
            if (write_all(fd, io, (size_t)n) < 0)
                break;
        }
    }
}

static void buf_puts(struct buf *b, const char *s)
{
    buf_append(b, s, strlen(s));
}

static void buf_printf(struct buf *b, const char *fmt, ...)
{
    char tmp[2048];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(tmp, sizeof(tmp), fmt, ap);
    va_end(ap);
    if (n < 0)
        return;
    if ((size_t)n >= sizeof(tmp))
        n = (int)sizeof(tmp) - 1;
    buf_append(b, tmp, (size_t)n);
}

/* ---- encoding helpers -------------------------------------------------- */
static int hexval(int c)
{
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

/* Percent-decode only; '+' is literal in paths.  Returns -1 on overflow. */
static int url_decode(const char *in, char *out, int cap)
{
    int o = 0;
    for (; *in; in++) {
        if (o >= cap - 1)
            return -1;
        if (*in == '%' && hexval((unsigned char)in[1]) >= 0 &&
            hexval((unsigned char)in[2]) >= 0) {
            out[o++] = (char)(hexval((unsigned char)in[1]) * 16 +
                              hexval((unsigned char)in[2]));
            in += 2;
        } else {
            out[o++] = *in;
        }
    }
    out[o] = 0;
    return 0;
}

static void xml_escape(const char *in, char *out, int cap)
{
    int o = 0;
    for (; *in && o < cap - 6; in++) {
        unsigned char c = (unsigned char)*in;
        if (c == '&') { memcpy(out + o, "&amp;", 5); o += 5; }
        else if (c == '<') { memcpy(out + o, "&lt;", 4); o += 4; }
        else if (c == '>') { memcpy(out + o, "&gt;", 4); o += 4; }
        else if (c == '"') { memcpy(out + o, "&quot;", 6); o += 6; }
        else if (c == '\'') { memcpy(out + o, "&apos;", 6); o += 6; }
        else if (c < 0x20 && c != '\t' && c != '\n' && c != '\r') {
            /* drop control chars illegal in XML 1.0 */
        } else out[o++] = (char)c;
    }
    out[o] = 0;
}

/* Percent-encode a path for use in <href>/Location; '/' and unreserved stay. */
static void url_encode_path(const char *in, char *out, int cap)
{
    static const char hex[] = "0123456789ABCDEF";
    int o = 0;
    for (; *in && o < cap - 4; in++) {
        unsigned char c = (unsigned char)*in;
        if (isalnum(c) || c == '/' || c == '-' || c == '_' || c == '.' ||
            c == '~' || c == '!' || c == '$' || c == '\'' ||
            c == '(' || c == ')' || c == '*' || c == '+' || c == ',' ||
            c == ';' || c == '=' || c == ':' || c == '@') {
            out[o++] = (char)c;
        } else {
            out[o++] = '%';
            out[o++] = hex[c >> 4];
            out[o++] = hex[c & 15];
        }
    }
    out[o] = 0;
}

/* Lexically resolve '.'/'..' segments; clamp at root.  Returns -1 on overflow. */
static int normalize_path(const char *in, char *out, int cap)
{
    char *seg[256];
    int nseg = 0;
    char work[MAX_PATH_LEN];
    if ((int)strlen(in) >= (int)sizeof(work))
        return -1;
    snprintf(work, sizeof(work), "%s", in);
    char *p = work;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        char *s = p;
        while (*p && *p != '/') p++;
        char saved = *p;
        *p = 0;
        if (!strcmp(s, ".")) {
            /* skip */
        } else if (!strcmp(s, "..")) {
            if (nseg > 0) nseg--;
        } else if (nseg < 256) {
            seg[nseg++] = s;
        } else {
            return -1;
        }
        if (saved) p++;
    }
    int o = 0;
    out[o++] = '/';
    for (int i = 0; i < nseg; i++) {
        if (i) {
            if (o >= cap - 2) return -1;
            out[o++] = '/';
        }
        size_t l = strlen(seg[i]);
        if ((int)l > cap - 1 - o) return -1;
        memcpy(out + o, seg[i], l);
        o += (int)l;
    }
    out[o] = 0;
    return 0;
}

/* e1web holds the launcher control token; refuse that subtree everywhere. */
static int is_denied(const char *real)
{
    static const char denyrel[] = "/e1-linux/e1web";
    size_t dl = sizeof(denyrel) - 1;
    if (!real || !*real)
        return 0;
    if (!strncmp(real, denyrel, dl) && (real[dl] == 0 || real[dl] == '/'))
        return 1;
    if (g_deny[0]) {
        size_t gl = strlen(g_deny);
        if (!strncmp(real, g_deny, gl) && (real[gl] == 0 || real[gl] == '/'))
            return 1;
    }
    return 0;
}

/* Map a normalized URL path to an absolute filesystem path inside the root.
 * Returns 0 ok, -1 denied/traversal, -2 missing parent (409). */
static int map_path(const char *norm, char *fs, int cap)
{
    char cand[MAX_PATH_LEN], real[PATH_MAX];
    int n;
    if (strcmp(g_cwd, "/") == 0)
        n = snprintf(cand, sizeof(cand), "%s", norm);
    else
        n = snprintf(cand, sizeof(cand), "%s%s", g_cwd, norm);
    if (n < 0 || (size_t)n >= sizeof(cand))
        return -3;

    if (!realpath(cand, real)) {
        /* target may not exist yet (PUT/MKCOL): resolve its parent */
        char parent[MAX_PATH_LEN], pr[PATH_MAX];
        char *slash = strrchr(cand, '/');
        if (!slash)
            return -2;
        const char *base = slash + 1;
        if (!*base)
            return -2;
        *slash = 0;
        n = snprintf(parent, sizeof(parent), "%s", cand[0] ? cand : "/");
        if (n < 0 || (size_t)n >= sizeof(parent))
            return -3;
        if (!realpath(parent, pr))
            return -2;
        n = snprintf(real, sizeof(real), "%s/%s", pr, base);
        if (n < 0 || (size_t)n >= sizeof(real))
            return -3;
    }

    /* containment: must stay under the effective base */
    if (strcmp(g_cwd, "/") != 0) {
        size_t cl = strlen(g_cwd);
        if (strncmp(real, g_cwd, cl) != 0 ||
            (real[cl] != 0 && real[cl] != '/'))
            return -1;
    }
    if (is_denied(real))
        return -1;
    n = snprintf(fs, cap, "%s", real);
    if (n < 0 || (size_t)n >= (size_t)cap)
        return -3;
    return 0;
}

/* ---- HTTP response helpers --------------------------------------------- */
static void http_date(time_t t, char *out, int cap)
{
    struct tm tm;
    gmtime_r(&t, &tm);
    strftime(out, (size_t)cap, "%a, %d %b %Y %H:%M:%S GMT", &tm);
}

static void send_headers(int fd, int code, const char *status,
                         const char *ctype, long long clen, const char *extra)
{
    char hdr[2048];
    char date[64];
    http_date(time(NULL), date, sizeof(date));
    int n = snprintf(hdr, sizeof(hdr),
                     "HTTP/1.1 %d %s\r\n"
                     "Date: %s\r\n"
                     "Server: e1webd\r\n"
                     "Connection: close\r\n",
                     code, status, date);
    if (ctype)
        n += snprintf(hdr + n, sizeof(hdr) - (size_t)n,
                      "Content-Type: %s\r\n", ctype);
    if (clen >= 0)
        n += snprintf(hdr + n, sizeof(hdr) - (size_t)n,
                      "Content-Length: %lld\r\n", clen);
    if (extra)
        n += snprintf(hdr + n, sizeof(hdr) - (size_t)n, "%s", extra);
    n += snprintf(hdr + n, sizeof(hdr) - (size_t)n, "\r\n");
    if (n > 0 && (size_t)n < sizeof(hdr))
        write_all(fd, hdr, (size_t)n);
}

static void simple_resp(int fd, int code, const char *status, const char *msg)
{
    char body[512];
    int n = snprintf(body, sizeof(body), "%d %s\n%s\n", code, status,
                     msg ? msg : "");
    send_headers(fd, code, status, "text/plain; charset=utf-8", n, NULL);
    write_all(fd, body, (size_t)n);
}

static const char *guess_type(const char *path)
{
    const char *dot = strrchr(path, '.');
    if (!dot)
        return "application/octet-stream";
    dot++;
    if (!strcasecmp(dot, "html") || !strcasecmp(dot, "htm")) return "text/html; charset=utf-8";
    if (!strcasecmp(dot, "txt") || !strcasecmp(dot, "md")) return "text/plain; charset=utf-8";
    if (!strcasecmp(dot, "xml")) return "application/xml; charset=utf-8";
    if (!strcasecmp(dot, "json")) return "application/json";
    if (!strcasecmp(dot, "jpg") || !strcasecmp(dot, "jpeg")) return "image/jpeg";
    if (!strcasecmp(dot, "png")) return "image/png";
    if (!strcasecmp(dot, "gif")) return "image/gif";
    if (!strcasecmp(dot, "svg")) return "image/svg+xml";
    if (!strcasecmp(dot, "pdf")) return "application/pdf";
    if (!strcasecmp(dot, "epub")) return "application/epub+zip";
    if (!strcasecmp(dot, "mp3")) return "audio/mpeg";
    if (!strcasecmp(dot, "wav")) return "audio/wav";
    if (!strcasecmp(dot, "css")) return "text/css";
    if (!strcasecmp(dot, "js")) return "application/javascript";
    return "application/octet-stream";
}

/* ---- PROPFIND ---------------------------------------------------------- */
static void prop_entry(struct buf *b, const char *href, const char *name,
                       const struct stat *st, int isdir)
{
    char eh[MAX_PATH_LEN * 3], en[MAX_PATH_LEN * 3];
    char lm[64], cd[64];
    url_encode_path(href, eh, sizeof(eh));
    xml_escape(name, en, sizeof(en));
    http_date(st->st_mtime, lm, sizeof(lm));
    struct tm tm;
    gmtime_r(&st->st_mtime, &tm);
    strftime(cd, sizeof(cd), "%Y-%m-%dT%H:%M:%SZ", &tm);
    buf_puts(b, "<D:response><D:href>");
    buf_puts(b, eh);
    buf_puts(b, "</D:href><D:propstat><D:prop>");
    if (isdir)
        buf_puts(b, "<D:resourcetype><D:collection/></D:resourcetype>");
    else
        buf_printf(b, "<D:resourcetype/><D:getcontentlength>%lld</D:getcontentlength>",
                   (long long)st->st_size);
    buf_printf(b, "<D:getlastmodified>%s</D:getlastmodified>", lm);
    buf_printf(b, "<D:creationdate>%s</D:creationdate>", cd);
    buf_printf(b, "<D:displayname>%s</D:displayname>", en);
    buf_printf(b, "<D:getetag>\"%llx-%llx\"</D:getetag>",
               (unsigned long long)st->st_mtime, (unsigned long long)st->st_size);
    if (isdir)
        buf_puts(b, "<D:iscollection>1</D:iscollection>");
    buf_puts(b, "</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>");
}

static void do_propfind(int fd, const char *fs, const char *norm, int depth)
{
    struct stat st;
    if (stat(fs, &st) < 0) {
        simple_resp(fd, 404, "Not Found", "resource does not exist");
        return;
    }
    int isdir = S_ISDIR(st.st_mode);
    struct buf b;
    buf_init(&b);
    buf_puts(&b, "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
                 "<D:multistatus xmlns:D=\"DAV:\">");
    /* the request target itself */
    char selfhref[MAX_PATH_LEN];
    snprintf(selfhref, sizeof(selfhref), "%s%s", norm,
             (isdir && norm[strlen(norm) - 1] != '/') ? "/" : "");
    const char *base = strrchr(norm, '/');
    base = base ? base + 1 : norm;
    char selfname[MAX_PATH_LEN];
    snprintf(selfname, sizeof(selfname), "%s", (*base ? base : "/"));
    prop_entry(&b, selfhref, selfname, &st, isdir);

    if (isdir && depth >= 1) {
        DIR *d = opendir(fs);
        if (d) {
            struct dirent *de;
            int entries = 0;
            time_t deadline = time(NULL) + MAX_DIR_SECONDS;
            while ((de = readdir(d)) != NULL) {
                if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..") ||
                    !strncmp(de->d_name, ".e1webd.dir.", 12))
                    continue;
                if (!dir_budget_ok(&b, &entries, deadline))
                    break;
                char childfs[MAX_PATH_LEN], childnorm[MAX_PATH_LEN];
                if (snprintf(childfs, sizeof(childfs), "%s/%s", fs, de->d_name) >=
                        (int)sizeof(childfs) ||
                    snprintf(childnorm, sizeof(childnorm), "%s%s%s", norm,
                             (norm[strlen(norm) - 1] == '/') ? "" : "/",
                             de->d_name) >= (int)sizeof(childnorm))
                    continue;
                struct stat cs;
                if (stat(childfs, &cs) < 0)
                    continue;
                int cd = S_ISDIR(cs.st_mode);
                char chref[MAX_PATH_LEN];
                if (snprintf(chref, sizeof(chref), "%s%s", childnorm,
                             cd ? "/" : "") >= (int)sizeof(chref))
                    continue;
                prop_entry(&b, chref, de->d_name, &cs, cd);
                if (b.oom)
                    break;
            }
            closedir(d);
        }
    }
    buf_puts(&b, "</D:multistatus>\n");
    if (b.oom) {
        int capped = (b.oom == 2);
        buf_free(&b);
        simple_resp(fd, capped ? 507 : 500,
                    capped ? "Insufficient Storage" : "Internal Server Error",
                    capped ? "directory too large" : "directory write failed");
        return;
    }
    buf_send(fd, &b, 207, "Multi-Status", "application/xml; charset=utf-8", "DAV: 1\r\n");
    buf_free(&b);
}

/* ---- GET / HEAD -------------------------------------------------------- */
static void dir_listing(int fd, const char *fs, const char *norm)
{
    struct buf b;
    buf_init(&b);
    char en[MAX_PATH_LEN * 3];
    xml_escape(norm, en, sizeof(en));
    buf_printf(&b, "<!DOCTYPE html><html><head><meta charset=\"utf-8\">"
                 "<title>Index of %s</title></head><body>"
                 "<h1>Index of %s</h1><ul>", en, en);
    if (strcmp(norm, "/") != 0)
        buf_puts(&b, "<li><a href=\"../\">../</a></li>");
    DIR *d = opendir(fs);
    if (d) {
        struct dirent *de;
        int entries = 0;
        time_t deadline = time(NULL) + MAX_DIR_SECONDS;
        while ((de = readdir(d)) != NULL) {
            if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, ".."))
                continue;
            if (!dir_budget_ok(&b, &entries, deadline))
                break;
            char childfs[MAX_PATH_LEN], childnorm[MAX_PATH_LEN];
            if (snprintf(childfs, sizeof(childfs), "%s/%s", fs, de->d_name) >=
                    (int)sizeof(childfs) ||
                snprintf(childnorm, sizeof(childnorm), "%s%s%s", norm,
                         (norm[strlen(norm) - 1] == '/') ? "" : "/",
                         de->d_name) >= (int)sizeof(childnorm))
                continue;
            struct stat cs;
            int cd = (stat(childfs, &cs) == 0 && S_ISDIR(cs.st_mode));
            char eh[MAX_PATH_LEN * 3], nameesc[MAX_PATH_LEN * 3];
            url_encode_path(childnorm, eh, sizeof(eh));
            xml_escape(de->d_name, nameesc, sizeof(nameesc));
            buf_printf(&b, "<li><a href=\"%s%s\">%s%s</a></li>",
                       eh, cd ? "/" : "", nameesc, cd ? "/" : "");
            if (b.oom)
                break;
        }
        closedir(d);
    }
    buf_puts(&b, "</ul><hr><p>e1webd</p></body></html>\n");
    if (b.oom) {
        int capped = (b.oom == 2);
        buf_free(&b);
        simple_resp(fd, capped ? 507 : 500,
                    capped ? "Insufficient Storage" : "Internal Server Error",
                    capped ? "directory too large" : "directory write failed");
        return;
    }
    buf_send(fd, &b, 200, "OK", "text/html; charset=utf-8", NULL);
    buf_free(&b);
}

static void do_get(int fd, const char *fs, const char *norm, int head_only)
{
    struct stat st;
    if (stat(fs, &st) < 0) {
        simple_resp(fd, 404, "Not Found", "resource does not exist");
        return;
    }
    if (S_ISDIR(st.st_mode)) {
        if (head_only) {
            send_headers(fd, 200, "OK", "text/html; charset=utf-8", -1, NULL);
            return;
        }
        dir_listing(fd, fs, norm);
        return;
    }
    if (!S_ISREG(st.st_mode)) {
        simple_resp(fd, 403, "Forbidden", "not a regular file");
        return;
    }
    int ffd = open(fs, O_RDONLY);
    if (ffd < 0) {
        simple_resp(fd, 403, "Forbidden", "cannot open file");
        return;
    }
    char lm[64];
    http_date(st.st_mtime, lm, sizeof(lm));
    char extra[256];
    snprintf(extra, sizeof(extra), "Last-Modified: %s\r\nAccept-Ranges: bytes\r\n", lm);
    send_headers(fd, 200, "OK", guess_type(fs), (long long)st.st_size, extra);
    if (!head_only) {
        char io[IO_CHUNK];
        ssize_t n;
        while ((n = read(ffd, io, sizeof(io))) > 0) {
            if (write_all(fd, io, (size_t)n) < 0)
                break;
        }
    }
    close(ffd);
}

/* ---- body draining ----------------------------------------------------- */
static int drain_body(int fd, long long clen)
{
    char io[IO_CHUNK];
    long long left = clen;
    while (left > 0) {
        size_t want = (size_t)(left > (long long)sizeof(io) ? (long long)sizeof(io) : left);
        struct pollfd p = { .fd = fd, .events = POLLIN };
        if (poll(&p, 1, REQ_TIMEOUT_MS) <= 0)
            return -1;
        ssize_t n = read(fd, io, want);
        if (n <= 0)
            return -1;
        left -= n;
    }
    return 0;
}

/* ---- PUT --------------------------------------------------------------- */
static void do_put(int fd, const char *fs, long long clen, int expect100)
{
    if (g_readonly) {
        if (expect100) drain_body(fd, clen);
        simple_resp(fd, 403, "Forbidden", "read-only server");
        return;
    }
    struct stat st;
    if (stat(fs, &st) == 0 && S_ISDIR(st.st_mode)) {
        if (expect100) drain_body(fd, clen);
        simple_resp(fd, 405, "Method Not Allowed", "cannot PUT onto a collection");
        return;
    }
    /* parent must exist and be a directory */
    char parent[MAX_PATH_LEN];
    snprintf(parent, sizeof(parent), "%s", fs);
    char *slash = strrchr(parent, '/');
    if (slash) *slash = 0;
    if (slash == parent) snprintf(parent, sizeof(parent), "/");
    struct stat ps;
    if (!slash || stat(parent, &ps) < 0 || !S_ISDIR(ps.st_mode)) {
        if (expect100) drain_body(fd, clen);
        simple_resp(fd, 409, "Conflict", "parent collection does not exist");
        return;
    }
    int existed = (stat(fs, &st) == 0);
    char tmp[MAX_PATH_LEN];
    int n = snprintf(tmp, sizeof(tmp), "%s/.e1webd.tmp.%ld.%lu",
                     parent, (long)getpid(), ++g_put_seq);
    if (expect100)
        write_all(fd, "HTTP/1.1 100 Continue\r\n\r\n", 25);
    if (n < 0 || (size_t)n >= sizeof(tmp)) {
        drain_body(fd, clen);
        simple_resp(fd, 414, "URI Too Long", "temporary path too long");
        return;
    }
    int ffd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, 0666);
    if (ffd < 0) {
        drain_body(fd, clen);
        simple_resp(fd, 403, "Forbidden", "cannot create temporary file");
        return;
    }
    char io[IO_CHUNK];
    long long left = clen;
    int err = 0;
    while (left > 0) {
        size_t want = (size_t)(left > (long long)sizeof(io) ? (long long)sizeof(io) : left);
        struct pollfd p = { .fd = fd, .events = POLLIN };
        if (poll(&p, 1, REQ_TIMEOUT_MS) <= 0) { err = 1; break; }
        ssize_t got = read(fd, io, want);
        if (got <= 0) { err = 1; break; }
        if (write_all(ffd, io, (size_t)got) < 0) { err = 1; break; }
        left -= got;
    }
    if (!err && existed)
        fchmod(ffd, st.st_mode & 0777);
    if (close(ffd) < 0)
        err = 1;
    if (err) {
        unlink(tmp);
        simple_resp(fd, 500, "Internal Server Error", "write failed");
        return;
    }
    if (rename(tmp, fs) < 0) {
        unlink(tmp);
        simple_resp(fd, 500, "Internal Server Error", "replace failed");
        return;
    }
    if (existed)
        simple_resp(fd, 204, "No Content", "");
    else
        simple_resp(fd, 201, "Created", "resource created");
}

/* ---- recursive delete / copy ------------------------------------------- */
static int rm_recursive(const char *path)
{
    struct stat st;
    if (lstat(path, &st) < 0)
        return -1;
    if (S_ISDIR(st.st_mode)) {
        DIR *d = opendir(path);
        if (!d)
            return -1;
        struct dirent *de;
        int rc = 0;
        while ((de = readdir(d)) != NULL) {
            if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, ".."))
                continue;
            char child[MAX_PATH_LEN];
            snprintf(child, sizeof(child), "%s/%s", path, de->d_name);
            if (rm_recursive(child) < 0)
                rc = -1;
        }
        closedir(d);
        if (rmdir(path) < 0)
            rc = -1;
        return rc;
    }
    return unlink(path);
}

static int copy_file(const char *src, const char *dst)
{
    int sfd = open(src, O_RDONLY);
    if (sfd < 0)
        return -1;
    struct stat st;
    if (fstat(sfd, &st) < 0) { close(sfd); return -1; }
    int dfd = open(dst, O_WRONLY | O_CREAT | O_TRUNC, st.st_mode & 0777);
    if (dfd < 0) { close(sfd); return -1; }
    char io[IO_CHUNK];
    ssize_t n;
    int rc = 0;
    while ((n = read(sfd, io, sizeof(io))) > 0) {
        if (write_all(dfd, io, (size_t)n) < 0) { rc = -1; break; }
    }
    if (n < 0) rc = -1;
    close(sfd);
    if (close(dfd) < 0) rc = -1;
    return rc;
}

static int copy_recursive(const char *src, const char *dst)
{
    struct stat st;
    if (lstat(src, &st) < 0)
        return -1;
    if (S_ISDIR(st.st_mode)) {
        if (mkdir(dst, st.st_mode & 0777) < 0 && errno != EEXIST)
            return -1;
        DIR *d = opendir(src);
        if (!d)
            return -1;
        struct dirent *de;
        int rc = 0;
        while ((de = readdir(d)) != NULL) {
            if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, ".."))
                continue;
            char s[MAX_PATH_LEN], t[MAX_PATH_LEN];
            snprintf(s, sizeof(s), "%s/%s", src, de->d_name);
            snprintf(t, sizeof(t), "%s/%s", dst, de->d_name);
            if (copy_recursive(s, t) < 0)
                rc = -1;
        }
        closedir(d);
        return rc;
    }
    if (S_ISREG(st.st_mode))
        return copy_file(src, dst);
    return -1;   /* symlinks/special files not copied */
}

/* ---- DELETE ------------------------------------------------------------ */
static void do_delete(int fd, const char *fs)
{
    if (g_readonly) {
        simple_resp(fd, 403, "Forbidden", "read-only server");
        return;
    }
    struct stat st;
    if (lstat(fs, &st) < 0) {
        simple_resp(fd, 404, "Not Found", "resource does not exist");
        return;
    }
    if (rm_recursive(fs) < 0) {
        simple_resp(fd, 500, "Internal Server Error", "delete failed");
        return;
    }
    simple_resp(fd, 204, "No Content", "");
}

/* ---- MKCOL ------------------------------------------------------------- */
static void do_mkcol(int fd, const char *fs, long long clen)
{
    if (clen > 0)
        drain_body(fd, clen);
    if (g_readonly) {
        simple_resp(fd, 403, "Forbidden", "read-only server");
        return;
    }
    struct stat st;
    if (stat(fs, &st) == 0) {
        simple_resp(fd, 405, "Method Not Allowed", "collection already exists");
        return;
    }
    char parent[MAX_PATH_LEN];
    snprintf(parent, sizeof(parent), "%s", fs);
    char *slash = strrchr(parent, '/');
    if (slash) *slash = 0;
    if (slash == parent) snprintf(parent, sizeof(parent), "/");
    struct stat ps;
    if (!slash || stat(parent, &ps) < 0 || !S_ISDIR(ps.st_mode)) {
        simple_resp(fd, 409, "Conflict", "parent collection does not exist");
        return;
    }
    if (mkdir(fs, 0777) < 0) {
        simple_resp(fd, 500, "Internal Server Error", "mkdir failed");
        return;
    }
    simple_resp(fd, 201, "Created", "collection created");
}

/* ---- COPY / MOVE ------------------------------------------------------- */
/* Extract the path component of a Destination header (absolute URL or path). */
static int dest_path(const char *dest, char *norm, int cap)
{
    char raw[MAX_PATH_LEN];
    const char *p = dest;
    if (!strncasecmp(p, "http://", 7) || !strncasecmp(p, "https://", 8)) {
        const char *scheme = strstr(p, "://");
        p = scheme ? scheme + 3 : p;
        const char *slash = strchr(p, '/');
        p = slash ? slash : "/";
    }
    int n = snprintf(raw, sizeof(raw), "%s", p);
    if (n < 0 || (size_t)n >= sizeof(raw))
        return -1;
    char *q = strchr(raw, '?');
    if (q) *q = 0;
    char dec[MAX_PATH_LEN];
    if (url_decode(raw, dec, sizeof(dec)) < 0)
        return -1;
    return normalize_path(dec, norm, cap);
}

static void do_copy_move(int fd, const char *src, const char *dest,
                         int overwrite, int is_move, long long clen)
{
    if (clen > 0)
        drain_body(fd, clen);
    if (g_readonly) {
        simple_resp(fd, 403, "Forbidden", "read-only server");
        return;
    }
    if (!dest || !*dest) {
        simple_resp(fd, 400, "Bad Request", "missing Destination header");
        return;
    }
    char dnorm[MAX_PATH_LEN], dst[MAX_PATH_LEN];
    if (dest_path(dest, dnorm, sizeof(dnorm)) < 0) {
        simple_resp(fd, 414, "URI Too Long", "destination too long");
        return;
    }
    int m = map_path(dnorm, dst, sizeof(dst));
    if (m == -3) {
        simple_resp(fd, 414, "URI Too Long", "destination too long");
        return;
    }
    if (m == -1) {
        simple_resp(fd, 403, "Forbidden", "destination denied");
        return;
    }
    if (m == -2) {
        simple_resp(fd, 409, "Conflict", "destination parent missing");
        return;
    }
    struct stat ss;
    if (lstat(src, &ss) < 0) {
        simple_resp(fd, 404, "Not Found", "source does not exist");
        return;
    }
    if (!strcmp(src, dst)) {
        simple_resp(fd, 403, "Forbidden", "source and destination identical");
        return;
    }
    /* refuse moving a collection into its own subtree */
    if (S_ISDIR(ss.st_mode)) {
        size_t sl = strlen(src);
        if (!strcmp(src, "/") ||
            (!strncmp(dst, src, sl) && (dst[sl] == '/' || dst[sl] == '\0'))) {
            simple_resp(fd, 409, "Conflict", "cannot copy into own subtree");
            return;
        }
    }
    int dexisted = (lstat(dst, &(struct stat){0}) == 0);
    if (dexisted && !overwrite) {
        simple_resp(fd, 412, "Precondition Failed", "destination exists");
        return;
    }
    /* destination parent must exist */
    char dparent[MAX_PATH_LEN];
    snprintf(dparent, sizeof(dparent), "%s", dst);
    char *slash = strrchr(dparent, '/');
    if (slash) *slash = 0;
    if (slash == dparent) snprintf(dparent, sizeof(dparent), "/");
    struct stat ps;
    if (!slash || stat(dparent, &ps) < 0 || !S_ISDIR(ps.st_mode)) {
        simple_resp(fd, 409, "Conflict", "destination parent missing");
        return;
    }
    char bak[MAX_PATH_LEN];
    int nb = snprintf(bak, sizeof(bak), "%s.e1webd.bak.%ld.%lu",
                      dst, (long)getpid(), ++g_put_seq);
    if (nb < 0 || (size_t)nb >= sizeof(bak) || lstat(bak, &(struct stat){0}) == 0) {
        simple_resp(fd, 500, "Internal Server Error", "backup name unavailable");
        return;
    }
    if (dexisted && rename(dst, bak) < 0) {
        simple_resp(fd, 500, "Internal Server Error", "cannot back up destination");
        return;
    }
    int rc;
    if (is_move) {
        rc = rename(src, dst);
        if (rc < 0 && errno == EXDEV) {
            rc = copy_recursive(src, dst);
            if (rc == 0)
                rc = rm_recursive(src);
        }
    } else {
        rc = copy_recursive(src, dst);
    }
    if (rc < 0) {
        if (dexisted) {
            rm_recursive(dst);
            if (rename(bak, dst) < 0)
                simple_resp(fd, 500, "Internal Server Error",
                            "operation failed and rollback failed");
            else
                simple_resp(fd, 500, "Internal Server Error",
                            is_move ? "move failed; rolled back" : "copy failed; rolled back");
        } else {
            rm_recursive(dst);
            simple_resp(fd, 500, "Internal Server Error",
                        is_move ? "move failed" : "copy failed");
        }
        return;
    }
    if (dexisted)
        rm_recursive(bak);
    if (dexisted)
        simple_resp(fd, 204, "No Content", "");
    else
        simple_resp(fd, 201, "Created", "");
}

/* ---- OPTIONS ----------------------------------------------------------- */
static void do_options(int fd)
{
    send_headers(fd, 200, "OK", NULL, 0,
                 "DAV: 1\r\n"
                 "MS-Author-Via: DAV\r\n"
                 "Allow: OPTIONS, GET, HEAD, PUT, DELETE, MKCOL, PROPFIND, COPY, MOVE\r\n"
                 "Accept-Ranges: bytes\r\n");
}

/* ---- request handling -------------------------------------------------- */
struct reqhdr {
    long long clen;
    int depth;          /* 0,1 ; 2 = infinity (treated as 1) */
    int overwrite;      /* 1 default, 0 = F */
    int expect100;
    char dest[MAX_PATH_LEN];
};

static void handle_client(int fd, const char *root, const char *peer)
{
    char line[MAX_LINE];
    char method[16], rawpath[MAX_PATH_LEN], proto[16];
    struct reqhdr h;
    memset(&h, 0, sizeof(h));
    h.depth = 1;
    h.overwrite = 1;

    if (geteuid() == 0) {
        if (chroot(root) < 0 || chdir("/") < 0) {
            simple_resp(fd, 500, "Internal Server Error", "cannot enter root");
            return;
        }
    } else {
        if (chdir(root) < 0) {
            simple_resp(fd, 500, "Internal Server Error", "cannot enter root");
            return;
        }
    }
    if (!getcwd(g_cwd, sizeof(g_cwd)))
        snprintf(g_cwd, sizeof(g_cwd), "/");

    int rl = read_line(fd, line, sizeof(line));
    if (rl < 0) {
        simple_resp(fd, 414, "URI Too Long", "request line too long");
        return;
    }
    if (rl == 0)
        return;
    if (sscanf(line, "%15s %4095s %15s", method, rawpath, proto) < 2 ||
        strlen(rawpath) >= sizeof(rawpath)) {
        simple_resp(fd, 400, "Bad Request", "malformed request line");
        return;
    }
    /* headers */
    for (;;) {
        int n = read_line(fd, line, sizeof(line));
        if (n < 0) {
            simple_resp(fd, 431, "Request Header Fields Too Large", "header too long");
            return;
        }
        if (n == 0)
            break;
        char *colon = strchr(line, ':');
        if (!colon)
            continue;
        *colon = 0;
        char *name = line;
        char *val = colon + 1;
        while (*val == ' ' || *val == '\t') val++;
        for (char *c = name; *c; c++) *c = (char)tolower((unsigned char)*c);
        if (!strcmp(name, "content-length")) {
            h.clen = strtoll(val, NULL, 10);
            if (h.clen < 0) h.clen = 0;
        } else if (!strcmp(name, "depth")) {
            if (!strcmp(val, "0")) h.depth = 0;
            else if (!strcmp(val, "1")) h.depth = 1;
            else h.depth = 2;   /* infinity */
        } else if (!strcmp(name, "destination")) {
            n = snprintf(h.dest, sizeof(h.dest), "%s", val);
            if (n < 0 || (size_t)n >= sizeof(h.dest)) {
                simple_resp(fd, 414, "URI Too Long", "destination too long");
                return;
            }
        } else if (!strcmp(name, "overwrite")) {
            h.overwrite = (val[0] == 'F' || val[0] == 'f') ? 0 : 1;
        } else if (!strcmp(name, "expect")) {
            if (strstr(val, "100-continue")) h.expect100 = 1;
        }
    }

    /* strip query/fragment, decode, normalize */
    char *q = strchr(rawpath, '?');
    if (q) *q = 0;
    q = strchr(rawpath, '#');
    if (q) *q = 0;
    char dec[MAX_PATH_LEN], norm[MAX_PATH_LEN];
    if (url_decode(rawpath, dec, sizeof(dec)) < 0) {
        simple_resp(fd, 414, "URI Too Long", "path too long");
        return;
    }
    if (dec[0] != '/') {
        simple_resp(fd, 400, "Bad Request", "path must be absolute");
        return;
    }
    if (normalize_path(dec, norm, sizeof(norm)) < 0) {
        simple_resp(fd, 414, "URI Too Long", "path too long");
        return;
    }

    char fs[MAX_PATH_LEN];
    int m = map_path(norm, fs, sizeof(fs));
    if (m == -3) {
        simple_resp(fd, 414, "URI Too Long", "path too long");
        return;
    }
    logmsg("%s %s %s -> %s (m=%d)", peer, method, norm, fs, m);

    if (!strcmp(method, "OPTIONS")) {
        do_options(fd);
        return;
    }
    if (m == -1) {
        if (h.clen > 0) drain_body(fd, h.clen);
        simple_resp(fd, 403, "Forbidden", "path denied");
        return;
    }
    if (m == -2 && strcmp(method, "PUT") && strcmp(method, "MKCOL")) {
        if (h.clen > 0) drain_body(fd, h.clen);
        simple_resp(fd, 409, "Conflict", "parent collection missing");
        return;
    }

    if (!strcmp(method, "PROPFIND")) {
        if (h.clen > 0) drain_body(fd, h.clen);
        int depth = (h.depth == 2) ? 1 : h.depth;
        do_propfind(fd, fs, norm, depth);
    } else if (!strcmp(method, "GET")) {
        do_get(fd, fs, norm, 0);
    } else if (!strcmp(method, "HEAD")) {
        do_get(fd, fs, norm, 1);
    } else if (!strcmp(method, "PUT")) {
        if (m == -2) {
            if (h.expect100) drain_body(fd, h.clen);
            simple_resp(fd, 409, "Conflict", "parent collection missing");
        } else {
            do_put(fd, fs, h.clen, h.expect100);
        }
    } else if (!strcmp(method, "DELETE")) {
        do_delete(fd, fs);
    } else if (!strcmp(method, "MKCOL")) {
        if (m == -2)
            simple_resp(fd, 409, "Conflict", "parent collection missing");
        else
            do_mkcol(fd, fs, h.clen);
    } else if (!strcmp(method, "COPY")) {
        do_copy_move(fd, fs, h.dest, h.overwrite, 0, h.clen);
    } else if (!strcmp(method, "MOVE")) {
        do_copy_move(fd, fs, h.dest, h.overwrite, 1, h.clen);
    } else {
        if (h.clen > 0) drain_body(fd, h.clen);
        simple_resp(fd, 501, "Not Implemented", "method not supported");
    }
}

static void usage(void)
{
    fprintf(stderr, "usage: e1webd -l IP -p PORT -r ROOT [-R] [-v]\n");
    exit(2);
}

int main(int argc, char **argv)
{
    const char *ip = NULL;
    const char *root = NULL;
    int port = 18096;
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
        snprintf(g_root, sizeof(g_root), "%.*s", (int)n, base);
        snprintf(g_deny, sizeof(g_deny), "%s/e1-linux/e1web", g_root);
    }

    signal(SIGPIPE, SIG_IGN);
    signal(SIGCHLD, SIG_IGN);

    lfd = tcp_listen(ip, port);
    if (lfd < 0) {
        fprintf(stderr, "e1webd: cannot listen on %s:%d (%d)\n", ip, port, lfd);
        return 1;
    }
    logmsg("e1webd: listening on %s:%d root=%s ro=%d", ip, port, g_root, g_readonly);

    for (;;) {
        struct sockaddr_in peer;
        socklen_t pl = sizeof(peer);
        char pbuf[32];
        int c = accept(lfd, (struct sockaddr *)&peer, &pl);
        if (c < 0)
            continue;
        inet_ntop(AF_INET, &peer.sin_addr, pbuf, sizeof(pbuf));
        if (fork() == 0) {
            close(lfd);
            handle_client(c, g_root, pbuf);
            close(c);
            _exit(0);
        }
        close(c);
    }
}