# levee

This project is made to integrate with my
[river](https://codeberg.org/river/river) window manager
[delta](https://github.com/cnsta/delta).

Status: Works but I'd say still alpha; I daily drive it.

## Configuration

levee reads `$XDG_CONFIG_HOME/levee/config.zon` (default `~/.config/levee/`)
each time it locks. Every field is optional, and
[`example-config.zon`](example-config.zon) shows them all.

Installation, every option, the command-line flags and the compositor
requirements are in [delta's docs](https://docs.cnst.dev/delta/levee/).

### Development

Run ReleaseSafe builds (`zig build -Doptimize=ReleaseSafe`, or `nix build`): a
Debug build decodes a 4K video background far too slowly to keep up.

`zig build -Dtest-auth=true` also builds `levee-test-auth`, which skips PAM and
accepts only the password `levee-test`. It exists to test levee in a nested
compositor.

### Disclaimer

This project started as clone of @ifreund's `waylock`. A fork and a playground
for me to work with and learn Zig. It has diverged quite a bit from its origins,
but the core is still there.

If you're looking for an actual general purpose wayland screenlocker, use
[waylock](https://isaacfreund.com/software/waylock).

### License

0BSD. The font is converted from
[Iosevka](https://github.com/be5invis/Iosevka) Term Slab:
`src/render/font_data.zig` is under the SIL Open Font License 1.1
(`src/render/OFL.txt`).
