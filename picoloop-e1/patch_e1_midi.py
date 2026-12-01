#!/usr/bin/env python3
"""Patch pinned picoloop PatternPlayer.cpp with a non-blocking BLE MIDI FIFO input."""
import sys
from pathlib import Path

path = Path(sys.argv[1])
src = path.read_text()

include_anchor = "#include <mutex>\n"
if include_anchor not in src:
    raise SystemExit("include anchor not found")
src = src.replace(include_anchor, include_anchor + "#include <fcntl.h>\n", 1)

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
         too quiet for a single-track MIDI node.  127 is the mixer max. */
      AM->setAudioVolume(127);
      e1_machine_ready = 1;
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
      m->setI(TRIG_TIME_MODE, 1);
      m->setI(TRIG_TIME_DURATION, 96);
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
