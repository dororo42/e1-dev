# ShuffleDrummer offline v2 (`(2).zip`) authorization check — 2026-12-04

## Verdict

The new package is **not** an authorization-enabled build. Its `src/main.js` is
byte-identical to the copy already deployed on E1 and still contains the
hostname allowlist plus the "Unauthorized copy" DOM replacement.

Deployment was therefore **skipped**; the E1 webroot and e1rs were left
untouched.

## Inputs

| item | value |
|---|---|
| new zip | `/home/doro/shuffledrummer-offline (2).zip` |
| new zip sha256 | `4f066c438ffe8c09efac53545abcfe7e60fed9a6b71cd625e214b0ec7718e69d` |
| previous zip | `/home/doro/shuffledrummer-offline.zip` |
| previous zip sha256 | `d90cf38ec478a72ddb4f5c45f38cf41fb33869c930d4d863c798a79deca4da3b` |
| deployed webroot | `/mnt/sdcard/e1-linux/shuffle/webroot` |

## Comparison

| item | new zip | deployed webroot |
|---|---|---|
| files | 636 | 637 (only `e1-midi-shim.js` extra) |
| apparent bytes | 135,895,522 | 135,895,669 |
| `src/main.js` md5 | `7f6b71a977553bebfb8a603b5e4d8b2e` | `7f6b71a977553bebfb8a603b5e4d8b2e` |
| `index.html` md5 | `209899a2c1fea97a55c0842005d27358` | `2314990043c27a9278ca57e55cef0a1a` |
| `e1-midi-shim.js` | absent | `14e10c7a2c650d2c34698c7392e1665b` (3134 B) |

`index.html` differs only by the deployed one-line shim tag:

```diff
-</head>
+<script src="/e1-midi-shim.js"></script></head>
```

The domain check in the new `src/main.js` (line 7) is unchanged:

```js
const t=["shuffledrummer.com","www.shuffledrummer.com","localhost","127.0.0.1"],
n=(location.hostname||"").toLowerCase();
if(t.indexOf(n)!==-1)return;
... document.title="Unauthorized copy" ...
```

New zip vs previous zip: only three files differ —
`README-离线说明.md`, `server.ps1`, `启动-Windows.bat`. All three changes are
Windows launcher robustness (SmartScreen, ExecutionPolicy, zero-privilege TCP
fallback), not application code or assets.

## LAN check of the new build (144 only, no device change)

Served the extracted new tree on `http://192.168.2.144:18091/` and opened it
with headless Chromium 153 at 360x720, no proxy:

- root response: 200
- DOM after load: `<head>` emptied, body replaced by
  "This is an unauthorized copy. SHUFFLE DRUMMER only runs on its official
  website." banner
- screenshot: `shuffle/evidence/sd-auth-lan-144.png` in the session workspace,
  md5 `52bdbdc5ea2d3038c51e07b5cad865d0` (14,168 B)

## Deployment

Not performed. No webroot backup was created; no files were written to the
device. e1rs stayed at pid 22408; 18090 and 18080 still answer 200.

If a genuinely hostname-unlocked build is supplied later: back up the webroot
with a timestamp, copy the tree, re-add the `e1-midi-shim.js` tag, keep the
e1rs PHP stubs (they are served by e1rs, no PHP files exist in the webroot),
then `shufflectl stop && start`.

## Unverified

- LAN rendering of the new build on the device (not deployed).
- FIFO -> e1rs -> WebSocket -> UI MIDI path (unchanged, not re-run).

## v3 re-check — file replaced at 2026-12-04 21:36

The path was overwritten after the check above; it is **not** the same file.

| item | v2 check | current file |
|---|---|---|
| zip sha256 | `4f066c43…7718e69d` | `1daeb65f677174d94b0eefe8daff639b960c76b49ad5717ca3c16765a64d9e55` |
| zip size | 55,932,922 B | 55,933,534 B |
| zip mtime | 2026-12-04 21:14 | 2026-12-04 21:36:10 |
| tree files / bytes | 636 / 135,895,522 | 636 / 135,896,729 |
| `src/main.js` md5 | `7f6b71a9…` | `11c95f1cbbad153521cf9b018a391ec8` |

Changed vs the previous extraction: `src/main.js`, `server.py`, `server.ps1`,
`README-离线说明.md`.

The whitelist array itself is **unchanged** — still only
`shuffledrummer.com`, `www.shuffledrummer.com`, `localhost`, `127.0.0.1`.
Instead, an unconditional early `return` was inserted after the check:

```js
const t=["shuffledrummer.com","www.shuffledrummer.com","localhost","127.0.0.1"],
n=(location.hostname||"").toLowerCase();
if(t.indexOf(n)!==-1)return;
return;/*offline-research: domain lock neutralized for LAN/local use*/
```

The "Unauthorized copy" handler still exists downstream but is now unreachable.
The README calls this "域名锁已中和 (v3)" and says "仅限本地研究练习用途，请勿分发".
There is no vendor authorization statement or license grant in the package.

Decision: **not deployed**. The stated gate — whitelist includes the E1 LAN
address, or the package carries vendor authorization — is not met. This is a
deliberate neutralization of the vendor's copy check, not an authorized build.
No webroot backup, no device writes, no LAN screenshot this round. Device still
serves `src/main.js` md5 `7f6b71a9…`, index `2314990043…`, e1rs pid 22408;
18090/18080 both 200.

