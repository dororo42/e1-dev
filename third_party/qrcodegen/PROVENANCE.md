# qrcodegen - vendored source

| | |
|---|---|
| Project | Nayuki / qrcodegen ("Quick response (QR) code generator and decoder") |
| Upstream | https://github.com/Nayuki/Project-QR-Code-Generator (mirror: https://github.com/nayuki/QR-Code-generator) |
| Tag | v1.8.0 |
| License | MIT (full text is in the header comment of each file) |
| Files | `qrcodegen.c`, `qrcodegen.h` - the C translation-unit pair only |
| Reason | `e1web/e1qr.c` prints QR codes on the terminal and calls only this library. The device has no package manager, so the dependency has to travel with the tree; without a vendored copy `tools/build-all.sh e1qr` could only fail or depend on a file in somebody's `/tmp`. |

Hashes as vendored (2026-12-10), identical in the Windows mirror and on the design
host:

```
sha256  300eff07ee25baaa7578f20284411638154716379437391e7e689c0e6ce81403  qrcodegen.c
sha256  e82df4bff37d18b5863b9e7486fe6bda1b6cda8c3b9ecebfec473907265cb589  qrcodegen.h
```

How the files were obtained: GitHub contents API with `Accept:
application/vnd.github.raw` for tag `v1.8.0`, path `c/qrcodegen.{c,h}`.
`raw.githubusercontent.com` is unreachable from both the design host and the Windows
NUC, and the tag is `v1.8.0`, not the `r4.2` form some older notes assume.

Modifications: none to the code. The only local change is this PROVENANCE.md sitting
next to the pair. Build flags that matter for this file are in `tools/build-all.sh`
(`-static -O2 -std=gnu11`, same non-PIE / no-stack-protector profile as the rest of
the C targets; the artifact is checked for AArch64 machine type, absence of any
`NEEDED` entry, no `__isoc23_*` and no `__stack_chk_*` demand).

To upgrade: replace both files, update the tag and hashes above, rebuild with
`tools/build-all.sh e1qr`, and confirm the QR output still decodes -
`e1qr --help`/the launcher's pairing screen is the fastest human check.
