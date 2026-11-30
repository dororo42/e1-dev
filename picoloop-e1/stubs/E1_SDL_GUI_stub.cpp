#include "SDL_GUI.h"

SDL_GUI::SDL_GUI() : screen(NULL), bmp_font(NULL), ttf_font(NULL), message(NULL), boxSize(31), boxOffset(20) {}
SDL_GUI::~SDL_GUI() {}

int  SDL_GUI::initVideo() { return 0; }
int  SDL_GUI::closeVideo() { return 0; }
void SDL_GUI::loadingScreen() {}
void SDL_GUI::middleBox(int x, int y, Uint32 c) { (void)x; (void)y; (void)c; }
void SDL_GUI::middleBoxNumberUp(int x, int y, Uint32 c) { (void)x; (void)y; (void)c; }
void SDL_GUI::middleBoxNumberDown(int x, int y, Uint32 c) { (void)x; (void)y; (void)c; }
void SDL_GUI::drawTTFTextLoadSaveBoxNumberUp(int x, int y, const char *txt) { (void)x; (void)y; (void)txt; }
void SDL_GUI::drawTTFTextLoadSaveBoxNumberDown(int x, int y, const char *txt) { (void)x; (void)y; (void)txt; }
void SDL_GUI::smallBox(int x, int y, Uint32 c) { (void)x; (void)y; (void)c; }
void SDL_GUI::smallBoxNumber(int n, int x, int y, Uint32 c) { (void)n; (void)x; (void)y; (void)c; }
void SDL_GUI::fullBox(int x, int y, int w, int h, Uint32 c) { (void)x; (void)y; (void)w; (void)h; (void)c; }
void SDL_GUI::emptyBox(int x, int y, int w, int h, Uint32 c) { (void)x; (void)y; (void)w; (void)h; (void)c; }
void SDL_GUI::drawBoxNumber(int n, Uint32 color) { (void)n; (void)color; }
int  SDL_GUI::openBMPFont() { return 1; }
void SDL_GUI::guiBMPText(int x, int y, const char *txt) { (void)x; (void)y; (void)txt; }
void SDL_GUI::drawBMPText(int x, int y, std::string txt) { (void)x; (void)y; (void)txt; }
void SDL_GUI::drawBMPTextNumber(int n, char *txt) { (void)n; (void)txt; }
int  SDL_GUI::openTTFFont() { return 1; }
int  SDL_GUI::guiTTFText(int x, int y, const char *txt) { (void)x; (void)y; (void)txt; return 0; }
void SDL_GUI::drawTTFTextNumberFirstLine(int n, const char *txt) { (void)n; (void)txt; }
void SDL_GUI::drawTTFTextNumberSecondLine(int n, const char *txt) { (void)n; (void)txt; }
void SDL_GUI::refresh() {}
void SDL_GUI::clearScreen() {}
void SDL_GUI::apply_surface(int x, int y, SDL_Surface *source, SDL_Surface *destination, SDL_Rect *clip) {
    (void)x; (void)y; (void)source; (void)destination; (void)clip;
}
SDL_Surface *SDL_GUI::loadBMP(const char *fn) { (void)fn; return NULL; }
