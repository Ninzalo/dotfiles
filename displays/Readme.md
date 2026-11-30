# swapDisplays

True A<->B toggle for the two MAG 274QF X24 displays.

States (wallpapers and the main flag always follow the **virtual** sides):

- **A (your target):** physical-left MAG = virtual left, non-main,
  "Dunes left.png"; physical-right MAG = virtual right, **main**,
  "Dunes right.png".
- **B (swapped):** the two MAGs exchange their virtual sides.

One run flips to the other state; a second run flips back. Both MAGs are kept
at 120 Hz (change `TARGET_HZ` at the top of the source if that ever changes).
Any broken wallpaper state (duplicate/lost per-display wallpapers) is
repaired automatically, because the wallpaper is enforced by virtual side
after every run — no "canonical state required" precondition.

## 3rd display (iPad via Sidecar / Screen Mirroring)

Any other attached display is **strictly untouched**: no geometry, wallpaper,
refresh-rate, or main-display change. The script snapshots its position and
wallpaper before the run and verifies both are unchanged after. It also
refuses to run if the main display is not one of the two MAGs.

## Identity (reconnect-safe, no EDID serial)

v2 does **not** identify the MAGs by EDID serial. Serials are read only for
change-detection warnings (e.g. "cable moved?"). The identity model:

- **MAG classification:** IORegistry per-display `ProductName` (contains
  "MAG"), with a 2560x1440 size fallback if ioreg data is missing.
- **Per-display port address:** the IORegistry crossbar's `ConnectionMapping`
  maps each `DCPEXTk` role to a stable Thunderbolt `Address` (here: left MAG
  = `0.2.2`, right MAG = `0.2.1`); each display's DCP subtree carries its
  role. Port addresses survive reboots, reconnects, and EDID changes (as long
  as the cable stays in the port).
- **CG display <-> port:** active external displays in unit order correspond
  one-to-one with connected DCPs in DCPIndex order (count-guarded). Do NOT
  reintroduce a constant unit/DCP offset: the unit numbering shifted from
  2,3 to 0,1 when the built-in display left the active set, which is exactly
  what broke v1.
- **Physical left/right labels:** anchored once to the port addresses in
  `~/Library/Application Support/swapDisplays/sides.json`. Re-anchor any
  time the setup changes (cable moved to another port, new machine):
  `swapDisplays --anchor <side>` where <side> is the physical side of the
  display with the menu bar. Until anchored, runs still work — only the
  report labels and the A/B letter are suppressed.

## How it works

1. Classify displays: CG snapshot + ioreg (Shim nodes -> DCP index, role,
   product, serial; ConnectionMapping -> port address). Guard rails abort
   (zero changes) unless exactly two MAGs are present at 2560x1440 in the
   horizontal arrangement, and the main display is a MAG.
2. Build the plan (toggle: virtual-left -> (0,0)+main, virtual-right ->
   (-2560,0); repair: geometry unchanged).
3. Pre-read per-display wallpapers for the "others untouched" baseline —
   from the independent wallpaper truth when available (see below), else
   from the System Events list under a fallback rule.
4. Apply geometry (+ refresh) atomically via one CG transaction
   (`CGBeginDisplayConfiguration` / `CGConfigureDisplayOrigin` /
   `CGCompleteDisplayConfiguration(.forSession)`).
5. Wallpaper pass: derive the ACTUAL "desktop N" order from two independent
   facts (per-slot AppleScript list + per-position truth), set each MAG to
   its canonical wallpaper via that order, then fight the wallpaper agent —
   re-deriving the order and re-checking the truth on every pass until the
   truth matches. If both MAGs show the same file (order ambiguous), slot 1
   is probed with the other wallpaper once to break the ambiguity.
6. Final verification: geometry, main flag, refresh, wallpaper on every
   display (truth-preferred), and that every non-MAG display is untouched.

## Wallpaper truth (why no slot-order rule is trusted)

The legacy `get picture of every desktop` / `set picture of desktop N` API
numbers desktops in an order that is **not a stable function of the display
geometry**: it has been observed to flip after a wallpaper-agent timeline
rebuild (e.g. a client disconnect) with no geometry change at all. Every
rule-based mapping (left-to-right, main-first, id order…) verified as "OK"
in one session and silently swapped the screens in another — and a list
readback can never catch it, because set and readback share the same wrong
mapping (permutation invariance).

So the script verifies against an independent ground truth:

- **Per-position wallpapers:** the live wallpaper store
  (`~/Library/Application Support/com.apple.wallpaper/Store/Index.plist`)
  maps each display UUID to its current file.
- **UUID -> position:** the WallpaperAgent log (frame lines), queried with a
  2 h window; the result is cached in `sides.json` (`uuid_pos`, 24 h TTL)
  so steady-state runs make no log query.
- **The desktop order itself** is derived per pass by matching the per-slot
  list against the per-position truth.

If the truth sources are unavailable (no recent log events, no cache), the
script falls back to a named slot rule (`mainFirstThenYDescXAsc` by default)
and says so explicitly in the output ("unverified") — it never claims a
truth-based verification it did not perform.

## Usage

```
swapDisplays                  perform the toggle
swapDisplays --dry-run        show the plan, change nothing
swapDisplays --repair         fix wallpaper/refresh WITHOUT flipping
swapDisplays --state          show the current state report only
swapDisplays --anchor SIDE    SIDE=left|right: main (menu bar) is the
                              physical SIDE MAG; rewrites the state file
```

Run as `~/swapDisplays` (symlinked from `~` via the `upd` function in
`~/.zshrc`). Safe to call non-interactively from Apple Shortcuts. A lock file
refuses concurrent runs.

## Compile

```
swiftc -O swapDisplays.swift -o swapDisplays
```

## Exit codes

`0` success · `1` aborted or failed (a human-readable message on stderr says
exactly why; in that case no changes were made — except when noted, the
geometry may already be flipped while wallpaper convergence is still pending,
in which case re-running restores).
