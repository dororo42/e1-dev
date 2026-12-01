#ifndef E1_SDL_TTF_SHIM_H
#define E1_SDL_TTF_SHIM_H
#include "SDL.h"

typedef struct _TTF_Font TTF_Font;

static inline int TTF_Init(void) { return 0; }
static inline void TTF_Quit(void) {}
static inline TTF_Font *TTF_OpenFont(const char *file, int ptsize) { (void)file; (void)ptsize; return (TTF_Font *)1; }
static inline void TTF_CloseFont(TTF_Font *font) { (void)font; }
static inline SDL_Surface *TTF_RenderText_Solid(TTF_Font *font, const char *text, SDL_Color fg) {
    (void)font; (void)text; (void)fg; return NULL;
}
static inline SDL_Surface *TTF_RenderText_Blended(TTF_Font *font, const char *text, SDL_Color fg) {
    (void)font; (void)text; (void)fg; return NULL;
}
static inline const char *TTF_GetError(void) { return "e1-ttf-shim"; }

#endif
