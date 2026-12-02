#!/usr/bin/env python3
"""Patch pinned picoloop PatternPlayer.cpp with a non-blocking BLE MIDI FIFO input."""
import sys
from pathlib import Path

path = Path(sys.argv[1])
src = path.read_text()

include_anchor = "#include <mutex>\n"
if include_anchor not in src:
    raise SystemExit("include anchor not found")
src = src.replace(include_anchor, include_anchor + "#include <fcntl.h>\n#include <sys/stat.h>\n#include <stdlib.h>\n#include <string.h>\n", 1)

marker = "// Here is the while (1) { loop } of the application\nint seq()\n"
if marker not in src:
    raise SystemExit("seq marker not found")

midi_code = r'''#ifdef E1_HEADLESS_MIDI
static int e1_midi_fd_global = -1;
static int e1_midi_status = 0;
static int e1_midi_state = 0;
static int e1_midi_note = 0;
static FILE *e1_midi_log = NULL;
static int e1_machine_ready = 0;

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
};
static struct e1_tone e1_tone = { 0, 0, 12, 4, 30, 110, 24, 110, 50, 96, 0, 0, 96, 127 };
static time_t e1_tone_mtime = 0;

static void e1_tone_apply(void)
{
  if (!e1_machine_ready || M.empty() || M[0] == NULL) return;
  Machine *m = M[0];
  m->setI(OSC1_TYPE,         e1_tone.osc1);
  m->setI(OSC2_TYPE,         e1_tone.osc2);
  m->setI(OSC2_SCALE,        e1_tone.osc2_scale);
  m->setI(ADSR_ENV0_ATTACK,  e1_tone.attack);
  m->setI(ADSR_ENV0_DECAY,   e1_tone.decay);
  m->setI(ADSR_ENV0_SUSTAIN, e1_tone.sustain);
  m->setI(ADSR_ENV0_RELEASE, e1_tone.release);
  m->setI(FILTER1_CUTOFF,    e1_tone.cutoff);
  m->setI(FILTER1_RESONANCE, e1_tone.resonance);
  m->setI(ENV1_DEPTH,        e1_tone.env_depth);
  m->setI(LFO1_DEPTH,        e1_tone.lfo);
  AM->setAudioVolume(e1_tone.vol);
}

static void e1_tone_set_key(char *tok)
{
  char *eq = strchr(tok, '=');
  if (eq == NULL) return;
  *eq = 0;
  int n = atoi(eq + 1);
  if (n < 0) n = 0;
  if (n > 127) n = 127;
  const char *k = tok;
  if (!strcmp(k, "osc1"))       e1_tone.osc1 = n;
  else if (!strcmp(k, "osc2"))  e1_tone.osc2 = n;
  else if (!strcmp(k, "osc2_scale")) e1_tone.osc2_scale = n;
  else if (!strcmp(k, "attack")) e1_tone.attack = n;
  else if (!strcmp(k, "decay"))  e1_tone.decay = n;
  else if (!strcmp(k, "sustain")) e1_tone.sustain = n;
  else if (!strcmp(k, "release")) e1_tone.release = n;
  else if (!strcmp(k, "cutoff")) e1_tone.cutoff = n;
  else if (!strcmp(k, "resonance")) e1_tone.resonance = n;
  else if (!strcmp(k, "env_depth")) e1_tone.env_depth = n;
  else if (!strcmp(k, "lfo"))   e1_tone.lfo = n;
  else if (!strcmp(k, "trig_time")) e1_tone.trig_time = (n != 0) ? 1 : 0;
  else if (!strcmp(k, "duration")) e1_tone.duration = n;
  else if (!strcmp(k, "vol"))   e1_tone.vol = n;
}

static void e1_tone_load(void)
{
  struct stat st;
  if (stat("/tmp/e1-tone.conf", &st) != 0) return;
  if (st.st_mtime == e1_tone_mtime) return;
  e1_tone_mtime = st.st_mtime;
  FILE *f = fopen("/tmp/e1-tone.conf", "r");
  if (f == NULL) return;
  char buf[2048];
  size_t len = fread(buf, 1, sizeof(buf) - 1, f);
  fclose(f);
  buf[len] = 0;
  for (size_t i = 0; i < len; i++)
    if (buf[i] == 10 || buf[i] == 13 || buf[i] == 9) buf[i] = ' ';
  char *save = NULL;
  for (char *tok = strtok_r(buf, " ", &save); tok != NULL; tok = strtok_r(NULL, " ", &save))
    e1_tone_set_key(tok);
  e1_tone_apply();
}

static void e1_midi_trigger_note(int note, int velocity, bool note_on)
{
  if (M.empty() || M[0] == NULL) return;

  /* The E1 build compiles AudioMixer with -DFIXED (RK3308 has no FPU),
     which routes every sample through Machine::tick_fixed().  Only
     PBSynthMachine implements it; the default Picosynth falls back to
     the base class and outputs silence.  Switch track 0 once. */
  if (!e1_machine_ready)
    {
      MM[0]->setMachineType(SYNTH_PBSYNTH);
      /* init_monomixer_and_machine() sets every track amplitude to 0
         ("avoid trashing speakers"); only seq_update_track raises it from the
         pattern AMP parameter.  We bypass seq_update_track, so raise it here
         or the machine output is multiplied by zero. */
      MM[0]->setAmplitude(127);
      M[0] = MM[0]->getInput();
      FX[0] = MM[0]->getEffect();
      /* MonoMixer ctor defaults fx_depth=125 (feedback ~0.98) — the normal
         path resets it from the pattern FX1_DEPTH (default 0).  Bypassing it
         caused endless feedback howl after every note. */
      FX[0]->setDepth(0);
      FX[0]->setSpeed(0);
      /* Headless has no UI to raise the master volume; DEFAULT_VOLUME=64 is
         too quiet for a single-track MIDI node.  e1_tone.vol (default 127)
         carries it and is live-tunable via /tmp/e1-tone.conf. */
      e1_machine_ready = 1;
      e1_tone_apply();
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
  Machine *m = M[0];
  m->setI(NOTE_ON, 0);
  if (note_on)
    {
      m->setI(NOTE1, internal);
      m->setI(VELOCITY, vel);
      m->setI(TRIG_TIME_MODE, e1_tone.trig_time);
      m->setI(TRIG_TIME_DURATION, e1_tone.duration);
      m->setI(NOTE_ON, 1);
    }
}

static void e1_midi_consume_byte(unsigned char b)
{
  /* System real-time (0xF8-0xFF) may interleave anywhere: ignore.
     0xF0 starts a sysex dump (the SMC-PAD sends F0 7F 7F 06 04 F7 device
     inquiries) — swallow it until 0xF7; treating F0 as a status byte made
     the parser fire bogus notes from the payload bytes. */
  if (b >= 0xF8) return;
  if (b == 0xF0) { e1_midi_state = 5; return; }
  if (b == 0xF7) { if (e1_midi_state == 5) e1_midi_state = 0; return; }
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
          if (st == 0x90 && b > 0) e1_midi_trigger_note(e1_midi_note, b, true);
          else if (st == 0x80 || (st == 0x90 && b == 0)) e1_midi_trigger_note(e1_midi_note, b, false);
          e1_midi_state = 0;
        }
      break;
    }
}

static void e1_midi_poll(void)
{
  e1_tone_load();
  if (e1_midi_fd_global < 0)
    e1_midi_fd_global = open("/tmp/e1-picoloop-midi.fifo", O_RDONLY | O_NONBLOCK);
  if (e1_midi_fd_global < 0) return;

  unsigned char buf[256];
  ssize_t n;
  while ((n = read(e1_midi_fd_global, buf, sizeof(buf))) > 0)
    for (ssize_t i = 0; i < n; i++) e1_midi_consume_byte(buf[i]);
}
#endif

'''
src = src.replace(marker, midi_code + marker, 1)

call_anchor = "      handle_key();\n#endif\n      \n      seq_update_multiple_time_by_step();\n"
if call_anchor not in src:
    raise SystemExit("seq call anchor not found")
src = src.replace(call_anchor, "      handle_key();\n#endif\n#ifdef E1_HEADLESS_MIDI\n      e1_midi_poll();\n#endif\n      \n      seq_update_multiple_time_by_step();\n", 1)

path.write_text(src)
print("patched", path, "with E1_HEADLESS_MIDI")
