# chrome-oclp-gpu-fix

**Fix for Google Chrome and Brave "Hardware acceleration disabled" / "WebGL: Software only" on OpenCore Legacy Patcher Macs.**

Restores GPU acceleration in Google Chrome and Brave (Chromium 152+) on Intel Macs with Haswell/Broadwell
graphics running a newer macOS through [OpenCore Legacy Patcher](https://github.com/dortania/OpenCore-Legacy-Patcher).

Since Chromium 152 removed the macOS OpenGL backend, Chromium browsers need ANGLE's Metal backend.
On these Macs it refuses to create a Metal display, and the GPU process exits with:

```
GLDisplayEGL::Initialize failed.
Exiting GPU process due to errors during initialization
```

The browser then falls back to software: no WebGL, no WebGPU, and CPU-only rasterization and compositing.

## What was wrong (four separate problems)

| # | Problem | Fix in the shim |
|---|---------|-----------------|
| 1 | Chrome only allows the Metal backend on newer Mac models; it reads the machine model from IOKit. | Report `MacBookPro13,1` for `IOPlatformExpertDevice` → `model`, inside the GPU process only. The GPU itself is still reported as what it is. |
| 2 | ANGLE requires `-[MTLDevice supportsFamily:MTLGPUFamilyMac2]`. Haswell/Broadwell only report `Mac1`. | Answer `YES` for `MTLGPUFamilyMac2`; all other families are unchanged. |
| 3 | OCLP installs a Monterey-era `Metal.framework` (3802). ANGLE checks the OS version (15.x), then calls `-[MTLCompileOptions setMathMode:]`, which that framework does not have. The GPU process aborts on the first shader link. | Add the missing `MTLCompileOptions` selectors at runtime. `mathMode` maps onto `fastMathEnabled`; tuning-only knobs become no-ops. |
| 4 | The Monterey Metal compiler miscompiles byte unpacking (`unpack_snorm4x8_to_float`, `as_type<char4>`) of a value loaded from a `constant` buffer in a **vertex** function. ANGLE uses it in every WebGL vertex shader (`gl_Position.y *= unpack_snorm4x8_to_float(ANGLE_flipXY).w`), so `y` becomes 0 and every triangle is degenerate. WebGL reports no error but draws nothing; for example, Google Maps satellite view stays black. | Rewrite shader source before compilation: `unpack_snorm4x8_to_float` / `unpack_unorm4x8_to_float` become equivalent shift-based helpers, which compile correctly. |

## Supported browsers

| Browser | Tested version |
|---------|----------------|
| Google Chrome (also Beta / Dev / Canary) | 159.0.8154.113 |
| Brave Browser (also Beta / Nightly) | 1.101.68 (Chromium 159) |
| Chromium | detected, untested |

With no arguments, the scripts handle every supported browser found in `/Applications`; you can also pass app paths explicitly.

## How it is applied

- `<Browser> Helper (GPU)`, `(Aperitif)` and `(Aperitif GPU)` host the GPU process. Chromium 159 uses **Aperitif**. Each one's executable is renamed to `….real` and replaced by a tiny launcher. The launcher sets `DYLD_INSERT_LIBRARIES` to the shim and `execv`s the original, so the PID stays the same.
- Only those helper bundles are re-signed (ad hoc) so `dyld` accepts the shim. The browser executable and its framework keep the **vendor's signature** (Google, Brave). Keychain items and the profile are untouched.
- The shim does nothing outside a `--type=gpu-process` process. It also removes `DYLD_INSERT_LIBRARIES` from its own environment, so the variable is not passed to anything it spawns.
- Original helper bundles are backed up per browser and version, and `uninstall.sh` puts them back byte-for-byte.
- A LaunchAgent re-runs the patch when a browser updates or a supported browser is installed: it watches `/Applications` and each browser's versions folder, and also runs every 30 minutes. New versions are patched before they are first launched.

## Install

Requires an Intel Mac, Xcode Command Line Tools (`xcode-select --install`), and the browser in `/Applications`.

```bash
./scripts/install.sh      # build, patch all supported browsers, register auto re-patch agent
# quit the browser with Cmd+Q, reopen it, check chrome://gpu or brave://gpu
./scripts/check.sh                                  # optional: probe WebGL (Chrome) with a throwaway profile; checks that draws produce pixels
./scripts/check.sh "/Applications/Brave Browser.app" # same for Brave
```

To uninstall:

```bash
./scripts/uninstall.sh    # restore the original helpers, remove agent and files
```

If you patch while the browser is running, the change applies the next time you start it. Chromium remembers a failed GPU init for the whole session.

## Tested

MacBookPro11,1 (late 2013, Intel Iris 5100 / Haswell), macOS 15.8.3 via OCLP 2.5.1, Chrome 159.0.8154.113 and Brave 1.101.68.

`chrome://gpu` after patching:

```
Canvas: Hardware accelerated            Rasterization: Hardware accelerated
Compositing: Hardware accelerated       Video Decode/Encode: Hardware accelerated
WebGL: Hardware accelerated             WebGPU: Hardware accelerated (see limits)
WebGL renderer: ANGLE (Intel, ANGLE Metal Renderer: Intel Iris Graphics)
```

WebGL draws are verified pixel by pixel (`check.sh` draws a triangle and reads it back), and Google Maps satellite view renders. In WebGL stress tests (2000 draws/frame, Canvas 2D, CSS filters; 60 s on Chrome, 45 s on Brave), there were no GPU process crashes and no context loss.

## Known limits

- **WebGPU compute pipelines fail.** The Monterey Metal compiler on Haswell returns `Compiler encountered an internal error` for every compute pipeline. WebGPU render pipelines work at 60 fps. Sites see a WebGPU adapter, but compute work reports a pipeline error (no crash).
- The first seconds of a heavy WebGL page are slow while Metal shaders compile; the pipeline cache helps on later visits.
- Built and tested only on Haswell (Iris 5100). Broadwell (HD 6000 / Iris 6100) uses the same OCLP Metal stack and should behave the same, but that is untested. Reports are welcome.
- A future Chromium may call more macOS 15+ Metal API that OCLP's framework lacks. The GPU log will then show `unrecognized selector`. Add the selector to `backfillCompileOptions()` (or a similar backfill for another class).

## Search keywords

If you landed here from a search: this addresses Chrome / Brave / Chromium 152, 153, 154 … 159+ on OCLP-patched Intel Macs showing
`chrome://gpu` / `brave://gpu` → *Canvas: Software only, hardware acceleration disabled*, *WebGL: Software only*, *WebGPU: Disabled*,
`GLDisplayEGL::Initialize failed`, `Initialization of all (1) EGL display types failed`,
`Exiting GPU process due to errors during initialization`, or a GPU process crash with
`-[MTLCompileOptionsInternal setMathMode:]: unrecognized selector`.

Likely affected (same OCLP Metal 3802 stack; only the first is tested): MacBook Pro 11,1 / 11,2 / 11,3 (2013–2014, Iris 5100 / Iris Pro 5200),
MacBook Pro 12,1 (2015, Iris 6100), MacBook Air 6,x / 7,x (HD 5000 / HD 6000), iMac 14,1 (Iris Pro 5200), iMac 16,1 / 16,2 (HD 6000 / Iris Pro 6200), Mac mini 7,1 —
on macOS Sonoma 14 or Sequoia 15 via OpenCore Legacy Patcher. Intel Haswell / Broadwell, Intel Iris / HD Graphics, ANGLE Metal backend.

## Not affiliated with Google, Brave, Apple or Dortania. Use at your own risk.
