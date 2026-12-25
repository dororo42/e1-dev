# BLE MIDI notification filter for the E1 bridge.
#
# bluetoothctl prints each GATT notify as a "Value:" line followed by a line
# of hex bytes.  A raw BLE MIDI packet is [header][timestamp][message...],
# where header/timestamp are 0x80..0xBF.  Forwarding packets unchanged makes
# the headless engine's simple parser trip over 1-data-byte messages
# (program change 0xC0 / channel pressure 0xD0): it waits for a second data
# byte, consumes the next packet's header, and emits phantom notes.  The
# SMC-PAD sends 0xD9 aftertouch, which is exactly that case.
#
# This filter demuxes the BLE framing and re-emits one canonical packet per
# channel message: "80 80 <status> <data> [data]".  Only note on/off and CC
# are kept; pressure/pitch-bend/program change are dropped so the learned
# CC events are not buried under aftertouch traffic.  Running status inside
# a packet is expanded.
#
# Downstream the bridge converts each output line to raw bytes and appends
# them to /tmp/e1-picoloop-midi.fifo.
function h2d(c) {
    c = tolower(c)
    return hv[c]
}

function resetpkt() {
    inpk = 0
    tsc = 0
    st = -1
    need = 0
    nd = 0
    d1 = 0
    d2 = 0
    syx = 0
}

function emit2(st, a, b) {
    hi = int(st / 16)
    if (hi != 8 && hi != 9 && hi != 11) return
    if (batch)
        # hex + printf %b escape string; the bridge writes one frame per call
        # instead of forking printf once for every MIDI byte.
        printf "8080%02x%02x%02x \\%03o\\%03o\\%03o\\%03o\\%03o\n", \
            st, a, b, 128, 128, st, a, b
    else
        printf "8080%02x%02x%02x\n", st, a, b
}

function emit1(st, a) {
    # 0xC0 program change / 0xD0 channel pressure: not used, drop them.
    return
}

function feed(b) {
    if (b >= 248) return
    if (b == 240) { syx = 1; return }
    if (syx) { if (b == 247) syx = 0; return }
    if (!inpk) {
        if (b >= 128 && b <= 191) { inpk = 1; tsc = 1 }
        return
    }
    if (tsc) {
        # bit6 set = more timestamp bytes follow
        if (int(b / 64) % 2 == 0) tsc = 0
        return
    }
    if (b >= 128) {
        if (b <= 239) {
            st = b
            hi = int(b / 16)
            need = (hi == 12 || hi == 13) ? 1 : 2
            nd = 0
        }
        return
    }
    if (st < 0) return
    if (nd == 0) {
        d1 = b
        nd = 1
        if (need == 1) { emit1(st, d1); nd = 0 }
    } else {
        d2 = b
        nd = 0
        emit2(st, d1, d2)
    }
}

function parsehex(s,   i, b) {
    for (i = 1; i + 1 <= length(s); i += 2)
        feed(h2d(substr(s, i, 1)) * 16 + h2d(substr(s, i + 1, 1)))
}

BEGIN {
    for (i = 0; i < 10; i++) hv[sprintf("%d", i)] = i
    hv["a"] = 10; hv["b"] = 11; hv["c"] = 12
    hv["d"] = 13; hv["e"] = 14; hv["f"] = 15
}

{
    line = $0
    if (index(line, "Value:") && index(line, want)) { seen = 1; next }
    if (!seen) next
    # Strip only the bluetoothctl prompt up to its FIRST '#'.  A greedy
    # /^.*#/ used to eat the hex column as well whenever the bytes rendered
    # an ASCII '#' (0x23) — e.g. CC35 is exactly "80 80 b0 23 xx  ...#." —
    # silently dropping every CC35 frame (716 of them in one session).
    sub(/^[^#]*#/, "", line)
    nf = split(line, a, /[[:space:]]+/)
    hex = ""
    for (i = 1; i <= nf; i++) {
        if (a[i] ~ /^[0-9a-fA-F][0-9a-fA-F]$/) hex = hex a[i]
        else if (hex != "") break
    }
    seen = 0
    if (hex == "") next
    resetpkt()
    parsehex(hex)
}
