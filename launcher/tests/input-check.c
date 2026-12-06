#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

/* Device-specific regression tool: inspect first, then inject only an
 * explicitly requested tap/swipe. Coordinates are 0..319 panel pixels. */
static int fd;
static int has_slot;
static int has_touch;
static int has_major;
static int has_pressure;
static struct input_absinfo ax, ay;
static int bit(unsigned char *bits, int n) { return !!(bits[n / 8] & (1 << (n % 8))); }
static void event(unsigned short type, unsigned short code, int value) {
    struct input_event e;
    memset(&e, 0, sizeof(e));
    e.type = type; e.code = code; e.value = value;
    if (write(fd, &e, sizeof(e)) != sizeof(e)) { perror("write input"); exit(2); }
}
static void point(int x, int y, int first) {
    if (has_slot) event(EV_ABS, ABS_MT_SLOT, 0);
    if (first || !has_slot) event(EV_ABS, ABS_MT_TRACKING_ID, 42);
    event(EV_ABS, ABS_MT_POSITION_X, ax.minimum + x * (ax.maximum - ax.minimum) / 319);
    event(EV_ABS, ABS_MT_POSITION_Y, ay.minimum + y * (ay.maximum - ay.minimum) / 319);
    if (has_major) event(EV_ABS, ABS_MT_TOUCH_MAJOR, 8);
    if (has_pressure) event(EV_ABS, ABS_MT_PRESSURE, 30);
    if (first && has_touch) event(EV_KEY, BTN_TOUCH, 1);
    if (!has_slot) event(EV_SYN, SYN_MT_REPORT, 0);
    event(EV_SYN, SYN_REPORT, 0);
}
static int number(const char *s, int lo, int hi) {
    char *end;
    long n;
    errno = 0;
    n = strtol(s, &end, 10);
    if (errno || *end || n < lo || n > hi) { fprintf(stderr, "invalid argument\n"); exit(2); }
    return (int)n;
}
int main(int argc, char **argv) {
    unsigned char ab[(ABS_MAX + 8) / 8] = {0}, kb[(KEY_MAX + 8) / 8] = {0};
    char name[80] = {0};
    int inject = argc > 1;
    int roundtrip = inject && strcmp(argv[1], "--roundtrip") == 0;
    if (inject && !(argc == 7 && (strcmp(argv[1], "--swipe") == 0 || roundtrip))) {
        fprintf(stderr, "usage: input-check [--swipe|--roundtrip x1 y1 x2 y2 leg_ms]\n"); return 2;
    }
    fd = open("/dev/input/event0", inject ? O_RDWR : O_RDONLY);
    if (fd < 0) { perror("open input"); return 2; }
    if (ioctl(fd, EVIOCGNAME(sizeof(name)), name) < 0 ||
        ioctl(fd, EVIOCGBIT(EV_ABS, sizeof(ab)), ab) < 0 ||
        ioctl(fd, EVIOCGBIT(EV_KEY, sizeof(kb)), kb) < 0 ||
        ioctl(fd, EVIOCGABS(ABS_MT_POSITION_X), &ax) < 0 ||
        ioctl(fd, EVIOCGABS(ABS_MT_POSITION_Y), &ay) < 0) {
        perror("read input capabilities"); close(fd); return 2;
    }
    has_slot = bit(ab, ABS_MT_SLOT);
    has_touch = bit(kb, BTN_TOUCH);
    has_major = bit(ab, ABS_MT_TOUCH_MAJOR);
    has_pressure = bit(ab, ABS_MT_PRESSURE);
    printf("name=%s x=%d..%d y=%d..%d slot=%d touch=%d major=%d pressure=%d\n",
           name, ax.minimum, ax.maximum, ay.minimum, ay.maximum,
           has_slot, has_touch, has_major, has_pressure);
    if (inject) {
        int x1 = number(argv[2], 0, 319), y1 = number(argv[3], 0, 319);
        int x2 = number(argv[4], 0, 319), y2 = number(argv[5], 0, 319);
        int ms = number(argv[6], 50, 2000), steps = 20;
        if (strcmp(name, "st16xx") || !bit(ab, ABS_MT_TRACKING_ID)) {
            fprintf(stderr, "unexpected touch controller; refusing injection\n"); close(fd); return 2;
        }
        point(x1, y1, 1);
        for (int i = 1; i <= steps; i++) {
            usleep((unsigned int)(ms * 1000 / steps));
            point(x1 + (x2 - x1) * i / steps, y1 + (y2 - y1) * i / steps, 0);
        }
        if (roundtrip) {
            for (int i = 1; i <= steps; i++) {
                usleep((unsigned int)(ms * 1000 / steps));
                point(x2 + (x1 - x2) * i / steps, y2 + (y1 - y2) * i / steps, 0);
            }
        }
        if (has_slot) { event(EV_ABS, ABS_MT_SLOT, 0); event(EV_ABS, ABS_MT_TRACKING_ID, -1); }
        else event(EV_SYN, SYN_MT_REPORT, 0);
        if (has_touch) event(EV_KEY, BTN_TOUCH, 0);
        event(EV_SYN, SYN_REPORT, 0);
        printf("injected=%s %d,%d->%d,%d leg=%dms\n", roundtrip ? "roundtrip" : "swipe", x1, y1, x2, y2, ms);
    }
    close(fd);
    return 0;
}
