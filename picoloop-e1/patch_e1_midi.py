#!/usr/bin/env python3
"""Patch pinned picoloop sources with a non-blocking BLE MIDI FIFO input.

Usage:
  patch_e1_midi.py PatternPlayer.cpp   -> MIDI input + trigger + probes
  patch_e1_midi.py AudioEngine.cpp     -> periodic dump of buffer_out (probe)
"""
import sys
from pathlib import Path

path = Path(sys.argv[1])
src = path.read_text()

if "AudioEngine::processBuffer" in src:
    anchor = "  lock_audiocallback.unlock(); \n  bufferGenerated=0;"
    if anchor not in src:
        raise SystemExit("processBuffer anchor not found")
    probe = anchor + r'''

  {
    /* E1 probe: every ~200 callbacks, dump what the audio thread produced */
    static unsigned long e1_ebcalls = 0;
    e1_ebcalls++;
    if (e1_ebcalls % 200 == 0)
      {
        FILE *e1_ef = fopen("/tmp/e1-engine.log", "a");
        if (e1_ef != NULL)
          {
            int t1 = AM ? AM->tick() : -777;
            int t2 = AM ? AM->tick() : -777;
            fprintf(e1_ef, "calls=%lu len=%d out0=%d mid=%d last=%d tick1=%d tick2=%d\n",
                    e1_ebcalls, len, buffer_out_right[0],
                    buffer_out_right[len / 2], buffer_out_right[len - 1], t1, t2);
            fclose(e1_ef);
          }
      }
  }'''
    src = src.replace(anchor, probe, 1)
    path.write_text(src)
    print("patched", path, "with E1 engine probe")
    raise SystemExit(0)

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
      M[0] = MM[0]->getInput();
      FX[0] = MM[0]->getEffect();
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
      /* also sample the machine right after the trigger to see whether
         note-on actually starts producing non-zero samples */
      int m0 = M[0]->tick();
      int mm0 = MM[0]->tick();
      fprintf(e1_midi_log, "%d %d %d m=%d mm=%d\n", note, vel, note_on ? 1 : 0, m0, mm0);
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
  switch (e1_midi_state)
    {
    case 0:
      if (b & 0x80) e1_midi_state = 1;
      break;
    case 1:
      e1_midi_state = 2;
      break;
    case 2:
      if (b & 0x80) { e1_midi_status = b; e1_midi_state = 3; }
      else if (e1_midi_status) { e1_midi_note = b; e1_midi_state = 4; }
      break;
    case 3:
      if (b & 0x80) e1_midi_status = b;
      else { e1_midi_note = b; e1_midi_state = 4; }
      break;
    case 4:
      if (b & 0x80) { e1_midi_status = b; e1_midi_state = 3; }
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
  static unsigned long e1_probe_ticks = 0;
  static FILE *e1_probe = NULL;

  if (++e1_probe_ticks % 2000 == 0 && !M.empty() && M[0] != NULL && AM != NULL &&
      (int)MM.size() > 0 && MM[0] != NULL)
    {
      if (e1_probe == NULL) e1_probe = fopen("/tmp/e1-probe.log", "a");
      if (e1_probe != NULL)
        {
          /* Diagnostic: sample the mixer chain directly.  A break in the
             audio callback thread shows up as the driver writing silence
             while these samples are non-zero. */
          int mm = MM[0]->tick();
          int am = AM->tick();
          int mx = M[0]->tick();
          int fx = ((int)FX.size() > 0 && FX[0] != NULL) ? FX[0]->process_one_sample(8000) : -999;
          fprintf(e1_probe, "seqloop=%lu mm0=%d mixer=%d machine=%d fx=%d\n",
                  e1_probe_ticks, mm, am, mx, fx);
          fflush(e1_probe);
        }
    }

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
