# levee

This project is made to integrate with my
[river](https://codeberg.org/river/river) window manager
[delta](https://github.com/cnsta/delta).

Status: Works but I'd say still alpha; I daily drive it.

### Configuration

levee reads `$XDG_CONFIG_HOME/levee/config.zon` (default `~/.config/levee/`)
each time it locks; `-config <path>` picks another file and command-line flags
override it. Every field is optional, and a broken file is logged and ignored.
See [`example-config.zon`](example-config.zon) for every option.

The background is a solid color unless `.background.path` names an image (png,
bmp, tga, qoi, jpeg, gif) or a VP8/VP9 `.mp4`, which loops. Video is detected
from the file's content, so nothing else needs enabling.

`.fade.on_black`/`.fade.on_wake` run a command when the fade reaches black and
on the next input, e.g. `wlopm --off *`/`wlopm --on *`. The NixOS module's
wrapper passes those two as flags (`-on-black`/`-on-wake`), which win over the
config.

A clock sits above the password: `.clock.time` (default `%H:%M`) and
`.clock.date` (default `%A %d %B`) are `strftime` formats in your time zone, and
`""` hides a line (`-clock-time`/`-clock-date` on the command line). It updates
every minute, or every second when a format shows seconds, and stays right after
a suspend or a clock change.

levee needs a compositor with `ext-session-lock-v1`, `wl_subcompositor`,
`wp_viewporter` and `wp_single_pixel_buffer_manager_v1` (every wlroots
compositor has them). The fade also needs `ext-idle-notify-v1`.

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
