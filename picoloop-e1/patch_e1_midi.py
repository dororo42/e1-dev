#!/usr/bin/env python3
"""Patch pinned picoloop PatternPlayer.cpp with a non-blocking BLE MIDI FIFO input."""
import sys
from pathlib import Path

if len(sys.argv) != 2:
    raise SystemExit("usage: patch_e1_midi.py <PatternPlayer.cpp>")

path = Path(sys.argv[1])
src = path.read_text()

if "#ifdef E1_HEADLESS_MIDI" in src:
    print("already patched", path)
    raise SystemExit(0)

include_anchor = "#include <mutex>\n"
if include_anchor not in src:
    raise SystemExit("include anchor not found")
src = src.replace(
    include_anchor,
    include_anchor
    + "#include <fcntl.h>\n#include <sys/stat.h>\n#include <stdlib.h>\n"
    + "#include <string.h>\n#include <stdio.h>\n#include <time.h>\n"
    + "#include <unistd.h>\n#include <errno.h>\n",
    1,
)

marker = "// Here is the while (1) { loop } of the application\nint seq()\n"
if marker not in src:
    raise SystemExit("seq marker not found")

midi_code = r'''#ifdef E1_HEADLESS_MIDI
static int e1_midi_fd_global = -1;
static int e1_cmd_fd_global = -1;
static int e1_midi_status = 0;
static int e1_midi_state = 0;
static int e1_midi_note = 0;
static FILE *e1_midi_log = NULL;
static int e1_machine_ready = 0;
static int e1_poll_ctr = 0;
static unsigned long e1_state_seq = 0;
static unsigned long e1_midi_seq = 0;
static char e1_cmd_line[256];
static int e1_cmd_len = 0;
static int e1_cmd_overflow = 0;
static time_t e1_midi_last_s = 0;
static unsigned char e1_note_mode[128]; /* 0 off, 1 live, 2 grid */

/* ---- live tone tuning -------------------------------------------------
   /tmp/e1-tone.conf holds "key=value" pairs (whitespace/newline
   separated).  The engine re-reads it whenever its mtime changes, so the
   web UI can retune the synth without a rebuild or restart.  Defaults are
   an 8-bit lead: square oscs, short attack, mid decay, near-full sustain,
   fast release, bright filter.  trig_time=0 means notes sustain until the
   pad sends a real note-off. */
struct e1_tone
{
  int osc1, osc2, osc2_scale;
  int attack, decay, sustain, release;
  int cutoff, resonance, env_depth, lfo;
  int trig_time, duration, vol;
  int fx_depth, fx_speed;
};
static struct e1_tone e1_tone = { 0, 0, 12, 4, 30, 110, 24, 110, 50, 96, 0, 0, 96, 127, 0, 0 };
static long long e1_tone_stamp = 0;

/* Eight user presets loaded from /tmp/e1-preset0.conf .. e1-preset7.conf.
   padtoneN in map.conf selects one preset (-1 = use global e1_tone). */
static struct e1_tone e1_preset[8];
static long long e1_preset_stamp[8];
static int e1_preset_ready = 0;
static struct e1_tone *e1_tone_target = &e1_tone;

/* ---- SMC-PAD mapping ---------------------------------------------------
   /tmp/e1-map.conf, same hot-reload mechanism.  The pad is 16 notes
   (pad_base..+15), 8 knobs (CC cc_first..+7) and function buttons.  Knob
   targets and button notes are configurable because the exact CC/note
   numbers are learned from the pad via the midi ring log in
   /tmp/e1-state.json (the pad is not always on hand to test). */
enum { E1P_OFF = -1, E1P_BPM = 0, E1P_VOL, E1P_CUTOFF, E1P_RESONANCE, E1P_ATTACK,
       E1P_DECAY, E1P_SUSTAIN, E1P_RELEASE, E1P_LFO, E1P_ENVDEPTH,
       E1P_OSC1, E1P_OSC2, E1P_OSC2SCALE, E1P_FXDEPTH, E1P_FXSPEED };
static const char *e1_param_names[] =
  { "bpm", "vol", "cutoff", "resonance", "attack", "decay", "sustain",
    "release", "lfo", "env_depth", "osc1", "osc2", "osc2_scale",
    "fx_depth", "fx_speed" };

struct e1_map
{
  int pad_base;                    /* first pad note number */
  int pad_mode;                    /* 0 live trigger | 1 grid toggle */
  int track;                       /* selected track for grid mode */
  int cc_first;                    /* first knob CC number */
  int knob_cc[8];                  /* explicit CC number per knob, -1 = cc_first+i */
  int knob[8];                     /* param id per knob */
  int btn_play, btn_stop, btn_mode, btn_track, btn_clear; /* note ids, -1=off */
  int btn_cc_play, btn_cc_stop, btn_cc_mode, btn_cc_track, btn_cc_clear; /* CC ids, -1=off */
  int pad_note[16];                /* per-pad note override, -1 = pad_base+i */
  int pad_tone[16];                /* per-pad preset index, -1 = global tone */
};
static struct e1_map e1_map =
{
  52, 0, 0, 30,
  { 30, 31, 32, 33, 34, 35, 36, 37 },
  { E1P_BPM, E1P_CUTOFF, E1P_RESONANCE, E1P_ATTACK, E1P_DECAY,
    E1P_SUSTAIN, E1P_RELEASE, E1P_VOL },
  -1, -1, -1, -1, -1,
  27, 28, -1, -1, -1,
  { -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1 },
  { -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1 }
};
static long long e1_map_stamp = 0;

static int e1_parse_int(const char *s, int lo, int hi, int fallback)
{
  char *end = NULL;
  long v;
  if (s == NULL || *s == 0) return fallback;
  errno = 0;
  v = strtol(s, &end, 10);
  if (errno != 0 || end == s || *end != 0 || v < lo || v > hi) return fallback;
  return (int)v;
}

/* ---- midi learn ring -------------------------------------------------
   last 24 parsed note/cc events, exported in state.json so the web UI can
   show what the pad actually sends (MIDI learn without the pad nearby). */
static char e1_ev[24][32];
static int e1_ev_n = 0;

static void e1_ev_add(const char *s)
{
  e1_midi_seq++;
  if (e1_ev_n < 24)
    {
      snprintf(e1_ev[e1_ev_n], sizeof(e1_ev[0]), "%lu:%s", e1_midi_seq, s);
      e1_ev_n++;
    }
  else
    {
      memmove(e1_ev[0], e1_ev[1], 23 * sizeof(e1_ev[0]));
      snprintf(e1_ev[23], sizeof(e1_ev[0]), "%lu:%s", e1_midi_seq, s);
    }
}

/* Caller must hold lock_audiocallback. */
static void e1_tone_apply_to_locked(int t, const struct e1_tone *tn)
{
  if (!e1_machine_ready || t < 0 || t >= (int)M.size() || M[t] == NULL || tn == NULL) return;
  M[t]->setI(OSC1_TYPE,         tn->osc1);
  M[t]->setI(OSC2_TYPE,         tn->osc2);
  M[t]->setI(OSC2_SCALE,        tn->osc2_scale);
  M[t]->setI(ADSR_ENV0_ATTACK,  tn->attack);
  M[t]->setI(ADSR_ENV0_DECAY,   tn->decay);
  M[t]->setI(ADSR_ENV0_SUSTAIN, tn->sustain);
  M[t]->setI(ADSR_ENV0_RELEASE, tn->release);
  M[t]->setI(FILTER1_CUTOFF,    tn->cutoff);
  M[t]->setI(FILTER1_RESONANCE, tn->resonance);
  M[t]->setI(ENV1_DEPTH,        tn->env_depth);
  M[t]->setI(LFO1_DEPTH,        tn->lfo);
  if (t < (int)FX.size() && FX[t] != NULL)
    {
      FX[t]->setDepth(tn->fx_depth);
      FX[t]->setSpeed(tn->fx_speed);
    }
}

static void e1_tone_apply_locked(void)
{
  int t;
  if (!e1_machine_ready) return;
  for (t = 0; t < TRACK_MAX && t < (int)M.size(); t++)
    e1_tone_apply_to_locked(t, &e1_tone);
  AM->setAudioVolume(e1_tone.vol);
}

/* stamp the current tone into a pattern step so grid notes sound like the
   live tone; MACHINE_TYPE must be PBSynth (only fixed-point machine). */
static const struct e1_tone *e1_tone_for_pad(int pad)
{
  if (pad >= 0 && pad < 16 && e1_map.pad_tone[pad] >= 0 && e1_map.pad_tone[pad] < 8)
    return &e1_preset[e1_map.pad_tone[pad]];
  return &e1_tone;
}

static void e1_tone_into_pe(PatternElement *pe, const struct e1_tone *tn)
{
  if (tn == NULL) tn = &e1_tone;
  pe->set(OSC1_TYPE,         tn->osc1);
  pe->set(OSC2_TYPE,         tn->osc2);
  pe->set(OSC2_SCALE,        tn->osc2_scale);
  pe->set(ADSR_AMP_ATTACK,   tn->attack);
  pe->set(ADSR_AMP_DECAY,    tn->decay);
  pe->set(ADSR_AMP_SUSTAIN,  tn->sustain);
  pe->set(ADSR_AMP_RELEASE,  tn->release);
  pe->set(FILTER1_CUTOFF,    tn->cutoff);
  pe->set(FILTER1_RESONANCE, tn->resonance);
  pe->set(ENV1_DEPTH,        tn->env_depth);
  pe->set(LFO1_DEPTH,        tn->lfo);
  pe->set(FX1_DEPTH,         tn->fx_depth);
  pe->set(FX1_SPEED,         tn->fx_speed);
  pe->set(TRIG_TIME_DURATION, tn->duration);
  pe->set(AMP,               127);
  pe->set(MACHINE_TYPE,      SYNTH_PBSYNTH);
}

static int e1_param_id(const char *k)
{
  unsigned int i;
  for (i = 0; i < sizeof(e1_param_names) / sizeof(e1_param_names[0]); i++)
    if (!strcmp(k, e1_param_names[i])) return (int)i;
  return E1P_OFF;
}

static void e1_tone_set_key(char *tok)
{
  char *eq = strchr(tok, '=');
  if (eq == NULL) return;
  *eq = 0;
  int n = e1_parse_int(eq + 1, 0, 127, 0);
  const char *k = tok;
  struct e1_tone *tn = e1_tone_target ? e1_tone_target : &e1_tone;
  if (!strcmp(k, "osc1"))       tn->osc1 = n;
  else if (!strcmp(k, "osc2"))  tn->osc2 = n;
  else if (!strcmp(k, "osc2_scale")) tn->osc2_scale = n;
  else if (!strcmp(k, "attack")) tn->attack = n;
  else if (!strcmp(k, "decay"))  tn->decay = n;
  else if (!strcmp(k, "sustain")) tn->sustain = n;
  else if (!strcmp(k, "release")) tn->release = n;
  else if (!strcmp(k, "cutoff")) tn->cutoff = n;
  else if (!strcmp(k, "resonance")) tn->resonance = n;
  else if (!strcmp(k, "env_depth")) tn->env_depth = n;
  else if (!strcmp(k, "lfo"))   tn->lfo = n;
  else if (!strcmp(k, "trig_time")) tn->trig_time = (n != 0) ? 1 : 0;
  else if (!strcmp(k, "duration")) tn->duration = n;
  else if (!strcmp(k, "vol"))   tn->vol = n;
  else if (!strcmp(k, "fx_depth")) tn->fx_depth = n;
  else if (!strcmp(k, "fx_speed")) tn->fx_speed = n;
}

static void e1_map_set_key(char *tok)
{
  char *eq = strchr(tok, '=');
  if (eq == NULL) return;
  *eq = 0;
  const char *k = tok;
  char *v = eq + 1;
  int n = e1_parse_int(v, -1, 127, e1_map.pad_base);
  if (!strcmp(k, "pad_base"))      e1_map.pad_base = (n < 0) ? 0 : n;
  else if (!strcmp(k, "pad_mode")) e1_map.pad_mode = (n != 0) ? 1 : 0;
  else if (!strcmp(k, "track"))    { if (n >= 0 && n < TRACK_MAX) e1_map.track = n; }
  else if (!strcmp(k, "cc_first")) e1_map.cc_first = (n < 0) ? 0 : n;
  else if (!strncmp(k, "knobcc", 6) && strlen(k) == 7 && k[6] >= '1' && k[6] <= '8')
    e1_map.knob_cc[k[6] - '1'] = e1_parse_int(v, -1, 127, -1);
  else if (!strncmp(k, "knob", 4) && strlen(k) == 5 && k[4] >= '1' && k[4] <= '8')
    e1_map.knob[k[4] - '1'] = e1_param_id(v);
  else if (!strcmp(k, "btn_play"))  e1_map.btn_play = n;
  else if (!strcmp(k, "btn_stop"))  e1_map.btn_stop = n;
  else if (!strcmp(k, "btn_mode"))  e1_map.btn_mode = n;
  else if (!strcmp(k, "btn_track")) e1_map.btn_track = n;
  else if (!strcmp(k, "btn_clear")) e1_map.btn_clear = n;
  else if (!strcmp(k, "btn_cc_play"))  e1_map.btn_cc_play = n;
  else if (!strcmp(k, "btn_cc_stop"))  e1_map.btn_cc_stop = n;
  else if (!strcmp(k, "btn_cc_mode"))  e1_map.btn_cc_mode = n;
  else if (!strcmp(k, "btn_cc_track")) e1_map.btn_cc_track = n;
  else if (!strcmp(k, "btn_cc_clear")) e1_map.btn_cc_clear = n;
  else if (!strncmp(k, "pad", 3) && strlen(k) == 4 && k[3] >= '1' && k[3] <= '9')
    e1_map.pad_note[k[3] - '1'] = n;
  else if (!strncmp(k, "pad1", 4) && strlen(k) == 5 && k[4] >= '0' && k[4] <= '6')
    e1_map.pad_note[9 + (k[4] - '0')] = n;  /* pad10..pad16 -> idx 9..15 */
  else if (!strncmp(k, "padtone", 7) && strlen(k) >= 8)
    {
      int idx = e1_parse_int(k + 7, 1, 16, 0) - 1;
      if (idx >= 0) e1_map.pad_tone[idx] = e1_parse_int(v, -1, 7, -1);
    }
}

/* pad index for a received note: explicit pad<i> wins, else pad_base+i */
static int e1_pad_index(int note)
{
  int i, expect;
  for (i = 0; i < 16; i++)
    {
      expect = (e1_map.pad_note[i] >= 0) ? e1_map.pad_note[i] : e1_map.pad_base + i;
      if (note == expect) return i;
    }
  return -1;
}

/* generic "key=value" hot loader; returns 1 when the file was re-parsed */
static int e1_conf_load(const char *file, long long *cache,
                        void (*setter)(char *))
{
  struct stat st;
  if (stat(file, &st) != 0) return 0;
  long long stamp = (long long)st.st_mtim.tv_sec * 1000000000LL + st.st_mtim.tv_nsec;
  if (stamp == *cache) return 0;
  FILE *f = fopen(file, "r");
  if (f == NULL) return 0;
  char buf[2048];
  size_t len = fread(buf, 1, sizeof(buf) - 1, f);
  fclose(f);
  buf[len] = 0;
  for (size_t i = 0; i < len; i++)
    if (buf[i] == 10 || buf[i] == 13 || buf[i] == 9) buf[i] = ' ';
  char *save = NULL;
  for (char *tok = strtok_r(buf, " ", &save); tok != NULL; tok = strtok_r(NULL, " ", &save))
    setter(tok);
  *cache = stamp;
  return 1;
}

static void e1_trigger_on_track(int t, int note, int velocity, bool note_on)
{
  const struct e1_tone *tn;
  int pad;
  if (M.empty() || t < 0 || t >= (int)M.size() || M[t] == NULL) return;
  pad = e1_pad_index(note);
  tn = e1_tone_for_pad(pad);

  /* The E1 build compiles AudioMixer with -DFIXED (RK3308 has no FPU),
     which routes every sample through Machine::tick_fixed().  Only
     PBSynthMachine implements it; the default Picosynth falls back to
     the base class and outputs silence.  Switch every track once. */
  if (!e1_machine_ready)
    {
      int i;
      std::lock_guard<std::mutex> init_guard(lock_audiocallback);
      for (i = 0; i < TRACK_MAX && i < (int)MM.size(); i++)
        {
          MM[i]->setMachineType(SYNTH_PBSYNTH);
          /* init_monomixer_and_machine() sets every track amplitude to 0
             ("avoid trashing speakers"); only seq_update_track raises it from
             the pattern AMP parameter.  We bypass seq_update_track, so raise
             it here or the machine output is multiplied by zero. */
          MM[i]->setAmplitude(127);
          M[i] = MM[i]->getInput();
          FX[i] = MM[i]->getEffect();
          /* MonoMixer ctor defaults fx_depth=125 (feedback ~0.98) — the normal
             path resets it from the pattern FX1_DEPTH (default 0).  Bypassing
             it caused endless feedback howl after every note. */
          FX[i]->setDepth(0);
          FX[i]->setSpeed(0);
        }
      e1_machine_ready = 1;
      /* Headless has no UI to raise the master volume; DEFAULT_VOLUME=64 is
         too quiet for a single-track MIDI node.  e1_tone.vol carries it. */
      e1_tone_apply_locked();
    }

  int internal = note - 52 + 25;
  if (internal < 1) internal = 1;
  if (internal > 127) internal = 127;
  int vel = velocity;
  if (vel < 1) vel = 96;
  if (vel > 127) vel = 127;

  if (e1_midi_log == NULL) e1_midi_log = fopen("/tmp/e1-picoloop-triggers.log", "a");
  if (e1_midi_log != NULL)
    {
      fprintf(e1_midi_log, "%d %d %d\n", note, vel, note_on ? 1 : 0);
      fflush(e1_midi_log);
    }

  std::lock_guard<std::mutex> guard(lock_audiocallback);
  Machine *m = M[t];
  m->setI(NOTE_ON, 0);
  if (note_on)
    {
      e1_tone_apply_to_locked(t, tn);
      m->setI(NOTE1, internal);
      m->setI(VELOCITY, vel);
      m->setI(TRIG_TIME_MODE, tn->trig_time);
      m->setI(TRIG_TIME_DURATION, tn->duration);
      m->setI(NOTE_ON, 1);
    }
}

static void e1_grid_set(int t, int i, int on)
{
  if (t < 0 || t >= TRACK_MAX || i < 0 || i >= MAX_STEP_PER_TRACK) return;
  std::lock_guard<std::mutex> guard(lock_audiocallback);
  PatternElement &pe = P[t].getPatternElement(i);
  if (!on)
    {
      pe.set(NOTE_ON, 0);
      return;
    }
  pe.set(NOTE_ON, 1);
  if (pe.get(NOTE1) == 0) pe.set(NOTE1, i + 25);
  e1_tone_into_pe(&pe, e1_tone_for_pad(i));
}

static void e1_track_clear(int t)
{
  int i;
  if (t < 0 || t >= TRACK_MAX) return;
  std::lock_guard<std::mutex> guard(lock_audiocallback);
  for (i = 0; i < MAX_STEP_PER_TRACK; i++) P[t].getPatternElement(i).set(NOTE_ON, 0);
}

static void e1_knob_apply(int param, int val)
{
  int t;
  if (param == E1P_OFF) return;
  std::lock_guard<std::mutex> guard(lock_audiocallback);
  switch (param)
    {
    case E1P_BPM:
      bpm_current = 20.0f + (float)val * (500.0f - 20.0f) / 127.0f;
      for (t = 0; t < TRACK_MAX; t++) P[t].setBPM(bpm_current);
      refresh_bpm();
      break;
    case E1P_VOL:
      e1_tone.vol = val;
      AM->setAudioVolume(val);
      break;
    case E1P_CUTOFF:    e1_tone.cutoff = val; break;
    case E1P_RESONANCE: e1_tone.resonance = val; break;
    case E1P_ATTACK:    e1_tone.attack = val; break;
    case E1P_DECAY:     e1_tone.decay = val; break;
    case E1P_SUSTAIN:   e1_tone.sustain = val; break;
    case E1P_RELEASE:   e1_tone.release = val; break;
    case E1P_LFO:       e1_tone.lfo = val; break;
    case E1P_ENVDEPTH:  e1_tone.env_depth = val; break;
    case E1P_OSC1:      e1_tone.osc1 = val % 3; break;
    case E1P_OSC2:      e1_tone.osc2 = val % 3; break;
    case E1P_OSC2SCALE: e1_tone.osc2_scale = val; break;
    case E1P_FXDEPTH:
      e1_tone.fx_depth = val;
      for (t = 0; t < TRACK_MAX && t < (int)FX.size(); t++)
        if (FX[t] != NULL) FX[t]->setDepth(val);
      return;
    case E1P_FXSPEED:
      e1_tone.fx_speed = val;
      for (t = 0; t < TRACK_MAX && t < (int)FX.size(); t++)
        if (FX[t] != NULL) FX[t]->setSpeed(val);
      return;
    default: return;
    }
  if (param != E1P_BPM && param != E1P_VOL && param != E1P_FXDEPTH && param != E1P_FXSPEED)
    e1_tone_apply_locked();
}

static void e1_handle_note(int note, int vel, bool on)
{
  char ev[32];
  int valid = (note >= 0 && note < 128);
  int recorded = valid ? e1_note_mode[note] : 0;
  snprintf(ev, sizeof(ev), "note %d %d %d", note, vel, on ? 1 : 0);
  e1_ev_add(ev);

  if (on)
    {
      if (note == e1_map.btn_play)  { mmc_start = 1; return; }
      if (note == e1_map.btn_stop)   { mmc_stop = 1; return; }
      if (note == e1_map.btn_mode)   { e1_map.pad_mode = !e1_map.pad_mode; return; }
      if (note == e1_map.btn_track)  { e1_map.track = (e1_map.track + 1) % TRACK_MAX; return; }
      if (note == e1_map.btn_clear)  { e1_track_clear(e1_map.track); return; }

      if (valid) e1_note_mode[note] = e1_map.pad_mode ? 2 : 1;
      if (e1_map.pad_mode == 1)
        {
          int idx = e1_pad_index(note);
          if (idx >= 0)
            e1_grid_set(e1_map.track, idx, P[e1_map.track].getPatternElement(idx).get(NOTE_ON) ? 0 : 1);
          return;
        }
      e1_trigger_on_track(0, note, vel, true);
      return;
    }

  /* Release according to the mode recorded at note-on, so switching
     live/grid while a pad is held cannot leave a live note hanging. */
  if (valid) e1_note_mode[note] = 0;
  if (recorded == 2) return;
  e1_trigger_on_track(0, note, vel, false);
}

static void e1_midi_cc(int cc, int val)
{
  char ev[32];
  int idx;
  snprintf(ev, sizeof(ev), "cc %d %d", cc, val);
  e1_ev_add(ev);

  /* SMC-PAD function buttons send CC 25..29 as 127/0 pulses. */
  if (val >= 64)
    {
      if (cc == e1_map.btn_cc_play)  { mmc_start = 1; return; }
      if (cc == e1_map.btn_cc_stop)  { mmc_stop = 1; return; }
      if (cc == e1_map.btn_cc_mode)  { e1_map.pad_mode = !e1_map.pad_mode; return; }
      if (cc == e1_map.btn_cc_track) { e1_map.track = (e1_map.track + 1) % TRACK_MAX; return; }
      if (cc == e1_map.btn_cc_clear) { e1_track_clear(e1_map.track); return; }
    }

  /* Continuous knobs: explicit knobccN first, cc_first..+7 as fallback. */
  for (idx = 0; idx < 8; idx++)
    {
      int want = (e1_map.knob_cc[idx] >= 0) ? e1_map.knob_cc[idx] : e1_map.cc_first + idx;
      if (cc == want && e1_map.knob[idx] != E1P_OFF)
        {
          e1_knob_apply(e1_map.knob[idx], val);
          return;
        }
    }
}

static void e1_midi_reset_state(void)
{
  e1_midi_state = 0;
  e1_midi_status = 0;
  e1_midi_note = 0;
}

static void e1_midi_consume_byte(unsigned char b)
{
  time_t now = time(NULL);
  if (e1_midi_last_s != 0 && now > e1_midi_last_s + 1)
    e1_midi_reset_state();
  e1_midi_last_s = now;

  /* System real-time (0xF8-0xFF) may interleave anywhere: ignore.
     0xF0 starts a sysex dump (the SMC-PAD sends F0 7F 7F 06 04 F7 device
     inquiries) — swallow it until 0xF7; treating F0 as a status byte made
     the parser fire bogus notes from the payload bytes. */
  /* BLE MIDI header bytes (0x80..0xBF) carry a 6-bit timestamp; they are
     not 0xF8 system real-time, so the global 0xF8 filter remains valid. */
  if (b >= 0xF8) return;
  if (b == 0xF0) { e1_midi_state = 5; return; }
  if (b == 0xF7) { e1_midi_reset_state(); return; }
  if (e1_midi_state == 5) return;

  switch (e1_midi_state)
    {
    case 0:
      if (b & 0x80) e1_midi_state = 1;
      break;
    case 1:
      e1_midi_state = 2;
      break;
    case 2:
      if (b & 0x80) { if ((b & 0xf0) <= 0xE0) { e1_midi_status = b; e1_midi_state = 3; } else e1_midi_state = 0; }
      else if (e1_midi_status) { e1_midi_note = b; e1_midi_state = 4; }
      break;
    case 3:
      if (b & 0x80) { if ((b & 0xf0) <= 0xE0) e1_midi_status = b; else e1_midi_state = 0; }
      else { e1_midi_note = b; e1_midi_state = 4; }
      break;
    case 4:
      if (b & 0x80) { if ((b & 0xf0) <= 0xE0) { e1_midi_status = b; e1_midi_state = 3; } else e1_midi_state = 0; }
      else
        {
          int st = e1_midi_status & 0xf0;
          if (st == 0xB0) e1_midi_cc(e1_midi_note, b);
          else if (st == 0x90 && b > 0) e1_handle_note(e1_midi_note, b, true);
          else if (st == 0x80 || (st == 0x90 && b == 0)) e1_handle_note(e1_midi_note, b, false);
          e1_midi_state = 0;
        }
      break;
    }
}

/* ---- web command channel ---------------------------------------------
   one line per command, appended to /tmp/e1-cmd.fifo by the web API:
     play 0|1 | bpm <20-500> | step <t> <i> 0|1 | note <t> <i> <n>
     clr <t> | trig <t> <note> on|off | mode 0|1 | track <t> | retonize */
static void e1_cmd_exec(char *line)
{
  char *save = NULL;
  char *av[8];
  int ac = 0;
  int t, i, n;
  for (char *tk = strtok_r(line, " \t\r\n", &save); tk != NULL && ac < 8;
       tk = strtok_r(NULL, " \t\r\n", &save))
    av[ac++] = tk;
  if (ac == 0) return;

  if (!strcmp(av[0], "play"))
    {
      if (ac > 1 && !strcmp(av[1], "1")) mmc_start = 1;
      else if (ac > 1 && !strcmp(av[1], "0")) mmc_stop = 1;
    }
  else if (!strcmp(av[0], "bpm") && ac > 1)
    {
      n = atoi(av[1]);
      if (n < 20) n = 20;
      if (n > 500) n = 500;
      std::lock_guard<std::mutex> guard(lock_audiocallback);
      bpm_current = (float)n;
      for (t = 0; t < TRACK_MAX; t++) P[t].setBPM(bpm_current);
      refresh_bpm();
    }
  else if (!strcmp(av[0], "step") && ac > 3)
    e1_grid_set(atoi(av[1]), atoi(av[2]), (av[3][0] == '1' || av[3][0] == 'o') ? 1 : 0);
  else if (!strcmp(av[0], "note") && ac > 3)
    {
      t = atoi(av[1]); i = atoi(av[2]); n = atoi(av[3]);
      if (t >= 0 && t < TRACK_MAX && i >= 0 && i < MAX_STEP_PER_TRACK)
        {
          if (n < 0) n = 0;
          if (n > 127) n = 127;
          std::lock_guard<std::mutex> guard(lock_audiocallback);
          P[t].getPatternElement(i).set(NOTE1, n);
        }
    }
  else if (!strcmp(av[0], "clr") && ac > 1)
    e1_track_clear(atoi(av[1]));
  else if (!strcmp(av[0], "trig") && ac > 3 && (!strcmp(av[3], "on") || !strcmp(av[3], "off")))
    e1_trigger_on_track(e1_parse_int(av[1], 0, TRACK_MAX - 1, 0),
                        e1_parse_int(av[2], 0, 127, 0), 96,
                        !strcmp(av[3], "on"));
  else if (!strcmp(av[0], "mode") && ac > 1)
    e1_map.pad_mode = atoi(av[1]) ? 1 : 0;
  else if (!strcmp(av[0], "track") && ac > 1)
    {
      n = atoi(av[1]);
      if (n >= 0 && n < TRACK_MAX) e1_map.track = n;
    }
  else if (!strcmp(av[0], "retonize"))
    {
      std::lock_guard<std::mutex> guard(lock_audiocallback);
      for (t = 0; t < TRACK_MAX; t++)
        for (i = 0; i < MAX_STEP_PER_TRACK; i++)
          if (P[t].getPatternElement(i).get(NOTE_ON))
            e1_tone_into_pe(&P[t].getPatternElement(i), e1_tone_for_pad(i));
    }
}

static void e1_state_dump(void)
{
  FILE *f;
  int t, i, len;
  int snap_len[TRACK_MAX], snap_step[TRACK_MAX];
  int snap_notes[TRACK_MAX][MAX_STEP_PER_TRACK];
  char snap_cells[TRACK_MAX][MAX_STEP_PER_TRACK + 1];
  struct e1_tone snap_tone;
  int snap_playing, snap_bpm;

  {
    std::lock_guard<std::mutex> guard(lock_audiocallback);
    snap_tone = e1_tone;
    snap_playing = sequencer_playing;
    snap_bpm = (int)bpm_current;
    for (t = 0; t < TRACK_MAX; t++)
      {
        len = SEQ.getPatternSequencer(t).getPatternLength();
        if (len > MAX_STEP_PER_TRACK) len = MAX_STEP_PER_TRACK;
        if (len < 0) len = 0;
        snap_len[t] = len;
        snap_step[t] = SEQ.getPatternSequencer(t).getStep();
        for (i = 0; i < len; i++)
          {
            snap_cells[t][i] = P[t].getPatternElement(i).get(NOTE_ON) ? '1' : '0';
            snap_notes[t][i] = P[t].getPatternElement(i).get(NOTE1);
          }
        snap_cells[t][len] = 0;
      }
  }

  f = fopen("/tmp/e1-state.json.tmp", "w");
  if (f == NULL) return;
  fprintf(f, "{\"seq\":%lu,\"midi_seq\":%lu,\"playing\":%d,\"bpm\":%d,\"mode\":%d,\"track\":%d,\"tracks\":[",
          e1_state_seq, e1_midi_seq, snap_playing, snap_bpm, e1_map.pad_mode, e1_map.track);
  for (t = 0; t < TRACK_MAX; t++)
    {
      fprintf(f, "%s{\"len\":%d,\"step\":%d,\"cells\":\"%s\",\"notes\":[",
              t ? "," : "", snap_len[t], snap_step[t], snap_cells[t]);
      for (i = 0; i < snap_len[t]; i++)
        fprintf(f, "%s%d", i ? "," : "", snap_notes[t][i]);
      fprintf(f, "]}");
    }
  fprintf(f, "],\"tone\":{\"osc1\":%d,\"osc2\":%d,\"osc2_scale\":%d,\"attack\":%d,"
             "\"decay\":%d,\"sustain\":%d,\"release\":%d,\"cutoff\":%d,"
             "\"resonance\":%d,\"env_depth\":%d,\"lfo\":%d,\"trig_time\":%d,"
             "\"duration\":%d,\"vol\":%d,\"fx_depth\":%d,\"fx_speed\":%d},\"midi\":[",
          snap_tone.osc1, snap_tone.osc2, snap_tone.osc2_scale, snap_tone.attack,
          snap_tone.decay, snap_tone.sustain, snap_tone.release, snap_tone.cutoff,
          snap_tone.resonance, snap_tone.env_depth, snap_tone.lfo, snap_tone.trig_time,
          snap_tone.duration, snap_tone.vol, snap_tone.fx_depth, snap_tone.fx_speed);
  for (i = 0; i < e1_ev_n; i++)
    fprintf(f, "%s\"%s\"", i ? "," : "", e1_ev[i]);
  fprintf(f, "]}");
  fclose(f);
  if (rename("/tmp/e1-state.json.tmp", "/tmp/e1-state.json") == 0) e1_state_seq++;
}

static void e1_cmd_consume_byte(unsigned char b)
{
  if (b == 10 || b == 13)
    {
      if (!e1_cmd_overflow && e1_cmd_len > 0)
        {
          e1_cmd_line[e1_cmd_len] = 0;
          e1_cmd_exec(e1_cmd_line);
        }
      e1_cmd_len = 0;
      e1_cmd_overflow = 0;
      return;
    }
  if (e1_cmd_len < (int)sizeof(e1_cmd_line) - 1)
    e1_cmd_line[e1_cmd_len++] = (char)b;
  else
    e1_cmd_overflow = 1;
}

static void e1_midi_poll(void)
{
  unsigned char buf[256];
  ssize_t n;

  e1_tone_target = &e1_tone;
  if (e1_conf_load("/tmp/e1-tone.conf", &e1_tone_stamp, e1_tone_set_key))
    {
      std::lock_guard<std::mutex> guard(lock_audiocallback);
      e1_tone_apply_locked();
    }
  {
    int i;
    char path[64];
    struct e1_tone *old = e1_tone_target;
    for (i = 0; i < 8; i++)
      {
        if (!e1_preset_ready) e1_preset[i] = e1_tone;
        snprintf(path, sizeof(path), "/tmp/e1-preset%d.conf", i);
        e1_tone_target = &e1_preset[i];
        e1_conf_load(path, &e1_preset_stamp[i], e1_tone_set_key);
      }
    e1_tone_target = old;
    e1_preset_ready = 1;
  }
  e1_conf_load("/tmp/e1-map.conf", &e1_map_stamp, e1_map_set_key);

  /* cmd before midi: a "mode"/"track" command written just before a pad
     note must take effect in the same poll iteration */
  if (e1_cmd_fd_global < 0)
    e1_cmd_fd_global = open("/tmp/e1-cmd.fifo", O_RDONLY | O_NONBLOCK);
  /* Bound work per poll so a flood writer cannot starve the sequencer loop. */
  if (e1_cmd_fd_global >= 0)
    {
      int budget = 4096;
      while (budget > 0 && (n = read(e1_cmd_fd_global, buf, sizeof(buf))) > 0)
        {
          budget -= (int)n;
          for (ssize_t i = 0; i < n; i++) e1_cmd_consume_byte(buf[i]);
        }
    }

  if (e1_midi_fd_global < 0)
    e1_midi_fd_global = open("/tmp/e1-picoloop-midi.fifo", O_RDONLY | O_NONBLOCK);
  if (e1_midi_fd_global >= 0)
    {
      int budget = 4096;
      while (budget > 0 && (n = read(e1_midi_fd_global, buf, sizeof(buf))) > 0)
        {
          budget -= (int)n;
          for (ssize_t i = 0; i < n; i++) e1_midi_consume_byte(buf[i]);
        }
    }

  /* ~200 ms at the 1 ms seq() cadence */
  if (++e1_poll_ctr >= 200)
    {
      e1_poll_ctr = 0;
      e1_state_dump();
    }
}
#endif

'''
src = src.replace(marker, midi_code + marker, 1)

call_anchor = "      handle_key();\n#endif\n      \n      seq_update_multiple_time_by_step();\n"
if call_anchor not in src:
    raise SystemExit("seq call anchor not found")
src = src.replace(call_anchor, "      handle_key();\n#endif\n#ifdef E1_HEADLESS_MIDI\n      e1_midi_poll();\n#endif\n      \n      seq_update_multiple_time_by_step();\n", 1)

tmp = path.with_name(path.name + ".tmp")
tmp.write_text(src)
tmp.replace(path)
print("patched", path, "with E1_HEADLESS_MIDI")
