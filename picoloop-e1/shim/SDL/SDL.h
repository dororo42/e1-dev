#ifndef E1_SDL_SHIM_H
#define E1_SDL_SHIM_H

#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef uint8_t Uint8;
typedef uint16_t Uint16;
typedef uint32_t Uint32;
typedef uint64_t Uint64;
typedef int8_t Sint8;
typedef int16_t Sint16;
typedef int32_t Sint32;
typedef int64_t Sint64;
typedef int SDL_bool;

#define SDL_TRUE 1
#define SDL_FALSE 0

#define SDL_KEYDOWN 2
#define SDL_KEYUP 3

#define SDLK_LALT 1
#define SDLK_LCTRL 2
#define SDLK_SPACE 3
#define SDLK_LSHIFT 4
#define SDLK_UP 5
#define SDLK_DOWN 6
#define SDLK_LEFT 7
#define SDLK_RIGHT 8
#define SDLK_ESCAPE 9
#define SDLK_RETURN 10
#define SDLK_TAB 11
#define SDLK_BACKSPACE 12
#define SDLK_POWER 13
#define SDLK_PAUSE 14
#define SDLK_VOLUMEUP 15
#define SDLK_VOLUMEDOWN 16

#define AUDIO_S16 0x8010

typedef struct SDL_Rect {
    Sint16 x;
    Sint16 y;
    Uint16 w;
    Uint16 h;
} SDL_Rect;

typedef struct SDL_Color {
    Uint8 r;
    Uint8 g;
    Uint8 b;
    Uint8 unused;
} SDL_Color;

typedef struct SDL_Surface {
    int w;
    int h;
    int pitch;
    int depth;
    void *pixels;
} SDL_Surface;

typedef struct SDL_AudioSpec {
    int freq;
    Uint16 format;
    Uint8 channels;
    Uint8 silence;
    Uint16 samples;
    Uint16 padding;
    Uint32 size;
    void (*callback)(void *userdata, Uint8 *stream, int len);
    void *userdata;
} SDL_AudioSpec;

typedef struct SDL_AudioCVT {
    int needed;
    Uint16 src_format;
    Uint16 dst_format;
    double rate_incr;
    Uint8 *buf;
    int len;
    int len_cvt;
    int len_mult;
    double len_ratio;
    void (*filters[10])(struct SDL_AudioCVT *cvt, Uint16 format);
    int filter_index;
} SDL_AudioCVT;

typedef struct SDL_mutex {
    int reserved;
} SDL_mutex;

typedef struct SDL_Thread {
    int reserved;
} SDL_Thread;

static inline void SDL_Delay(Uint32 ms) { usleep((useconds_t)ms * 1000); }
static inline SDL_mutex *SDL_CreateMutex(void) { return (SDL_mutex *)calloc(1, sizeof(SDL_mutex)); }
static inline void SDL_DestroyMutex(SDL_mutex *m) { free(m); }
static inline int SDL_LockMutex(SDL_mutex *m) { (void)m; return 0; }
static inline int SDL_UnlockMutex(SDL_mutex *m) { (void)m; return 0; }
static inline int SDL_Init(Uint32 flags) { (void)flags; return 0; }
static inline int SDL_InitSubSystem(Uint32 flags) { (void)flags; return 0; }
static inline void SDL_Quit(void) {}
static inline void SDL_QuitSubSystem(Uint32 flags) { (void)flags; }
static inline const char *SDL_GetError(void) { return "e1-sdl-shim"; }
static inline void SDL_ClearError(void) {}
static inline int SDL_ShowCursor(int toggle) { (void)toggle; return 0; }
static inline int SDL_FillRect(SDL_Surface *s, SDL_Rect *r, Uint32 c) { (void)s; (void)r; (void)c; return 0; }
static inline int SDL_Flip(SDL_Surface *s) { (void)s; return 0; }
static inline Uint32 SDL_MapRGB(SDL_Surface *s, Uint8 r, Uint8 g, Uint8 b) { (void)s; (void)r; (void)g; (void)b; return 0; }
static inline int SDL_LoadWAV(const char *file, SDL_AudioSpec *spec, Uint8 **audio_buf, Uint32 *audio_len) {
    (void)file; (void)spec; (void)audio_buf; (void)audio_len; return -1;
}
static inline SDL_Surface *SDL_CreateRGBSurface(Uint32 flags, int w, int h, int depth, Uint32 rm, Uint32 gm, Uint32 bm, Uint32 am) {
    SDL_Surface *s = (SDL_Surface *)calloc(1, sizeof(SDL_Surface));
    if (!s) return NULL;
    s->w = w; s->h = h; s->depth = depth;
    (void)flags; (void)rm; (void)gm; (void)bm; (void)am;
    return s;
}
static inline SDL_Surface *SDL_CreateRGBSurfaceWithFormat(Uint32 flags, int w, int h, int depth, Uint32 format) {
    return SDL_CreateRGBSurface(flags, w, h, depth, 0, 0, 0, format);
}
static inline void SDL_FreeSurface(SDL_Surface *s) { free(s); }
static inline int SDL_BuildAudioCVT(SDL_AudioCVT *cvt, Uint16 src, Uint8 sch, int srate, Uint16 dst, Uint8 dch, int drate) {
    if (!cvt) return -1;
    memset(cvt, 0, sizeof(*cvt));
    (void)src; (void)sch; (void)srate; (void)dst; (void)dch; (void)drate;
    return 0;
}
static inline int SDL_ConvertAudio(SDL_AudioCVT *cvt) { (void)cvt; return 0; }

#endif
