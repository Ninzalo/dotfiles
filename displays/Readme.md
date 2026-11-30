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
3. Pre-read the wallpaper list (System Events) for the "others untouched"
   baseline; the desktop-slot ordering rule is re-derived from live geometry
   (measured: bottom-most display first, then left-to-right).
4. Apply geometry (+ refresh) atomically via one CG transaction
   (`CGBeginDisplayConfiguration` / `CGConfigureDisplayOrigin` /
   `CGCompleteDisplayConfiguration(.forSession)`), then set the two MAG
   wallpaper slots to their canonical wallpapers.
5. Fight loop: WallpaperAgent re-applies its memory for a few seconds after a
   reconfiguration, so the script re-reads and re-sets until a clean read.
6. Final verification: geometry, main flag, refresh, wallpaper on every
   display, and that every non-MAG display is byte-for-byte untouched.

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
