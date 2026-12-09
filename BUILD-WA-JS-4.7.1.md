# Reproducible WA-JS v4.7.1 compatibility build

This procedure builds WA-JS from the exact requested base commit and applies the two source-level compatibility changes validated with WA-HQ-PTT.

## Pinned source

- Repository: `https://github.com/wppconnect-team/wa-js.git`
* Base commit: `8e74a060`
* LID patch: `patches/wa-js-v4.7.1-lid-getter.patch`
* Link-preview patch: `patches/wa-js-v4.7.1-link-preview.patch`
* Generated output: `out/wppconnect-wa.js`

The generated bundle and temporary checkout are intentionally not committed.

## Tested build environment

```text
Node.js v26.14.0
npm 11.21.3
Git 2.52.0.windows.1
Windows 11
```

## Build

From the WA-HQ-PTT repository root:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\\scripts\\build-wa-js-v4.7.1.ps1
```

The script:

1. Creates a clean temporary work directory.
2. Clones upstream WA-JS.
3. Checks out commit `8e74a060` in detached mode.
4. Applies the LID getter compatibility patch.
5. Applies the native link-preview compatibility patch.
6. Verifies both source changes.
7. Runs `npm ci` using the committed lock file.
8. Runs `npm run build:prd`.
9. Copies the bundle to `out/wppconnect-wa.js`.
10. Prints Node, npm, Git, output size, and SHA-256.

## Compatibility changes

### LID getter

`src/conn/functions/getMyUserLid.ts` uses `UserPrefs.getMaybeMeLidUser()` instead of `UserPrefs.getMeLidUserOrThrow()`. This prevents HQ sending from failing on clients where the throwing getter is unavailable.

### Native link previews

`src/chat/functions/prepareLinkPreview.ts` retains the explicit `prepareLinkPreview()` API but removes the global `loader.onFullReady()` wrappers around WhatsApp's native `getABPropConfigValue` and `genMinimalLinkPreview` functions. This preserves native composer URL previews after HQ recording and sending.

## Verified output

A successful build in the environment above produced:

```text
Bytes: 543570
SHA-256: 206b5be0530951d6f70662139f4a6c0e2f069d91d79355746683320eee339da5
```

## Test checklist

Record the exact WhatsApp Desktop build and whether Stable or Beta was tested.

- [ ] URL preview works before recording.
- [ ] HQ recording starts and sends successfully.
- [ ] URL preview works after sending.
- [ ] HQ recording cancellation works.
- [ ] URL preview works after cancellation.
- [ ] WhatsApp does not reload unexpectedly.
- [ ] Android playback works at 1x, 1.5x, and 2x.
- [ ] iPhone playback works with sound at 1x, 1.5x, and 2x.

