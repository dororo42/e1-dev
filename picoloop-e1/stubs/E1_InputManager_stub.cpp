#include "InputManager.h"
#include "Master.h"
#include <stdlib.h>
#include <string.h>

static int e1_headless_confirm_sent = 0;

InputManager::InputManager()
    : last_key(0), last_event(0), quit(0), escape(0) {
#ifdef __SDL12__
    m_key_state = (int *)calloc(MAX_KEY, sizeof(int));
    m_key_repeat = (int *)calloc(MAX_KEY, sizeof(int));
#else
    m_key_state.clear();
    m_key_repeat.clear();
#endif
}

InputManager::~InputManager() {
#ifdef __SDL12__
    free(m_key_state);
    free(m_key_repeat);
#endif
}

void InputManager::init() {}
int InputManager::handleKey() {
    if (!e1_headless_confirm_sent) {
        e1_headless_confirm_sent = 1;
        last_key = BUTTON_A;
        last_event = KEYPRESSED;
        return 1;
    }
    return 0;
}
int InputManager::shouldExit() { return quit; }
int InputManager::updateState(int symbol, int state) {
    last_key = symbol;
    last_event = state;
    return 0;
}
int InputManager::updateStateNoKeyPress() { return 0; }
void InputManager::clearStateAndRepeat() {
#ifdef __SDL12__
    memset(m_key_state, 0, MAX_KEY * sizeof(int));
    memset(m_key_repeat, 0, MAX_KEY * sizeof(int));
#else
    m_key_state.clear();
    m_key_repeat.clear();
#endif
    last_key = 0;
    last_event = 0;
}
void InputManager::printState() {}
int InputManager::lastKey() { return last_key; }
int InputManager::lastEvent() { return last_event; }
void InputManager::clearLastKeyEvent() { last_key = 0; last_event = 0; }
mapii &InputManager::keyState() { return m_key_state; }
mapii &InputManager::keyRepeat() { return m_key_repeat; }
