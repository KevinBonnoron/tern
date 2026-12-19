# Melody

A player for [Melody Manager](https://github.com/KevinBonnoron/melody-manager) in a Tern pane: the playing track with its cover, the transport, the volume, where it plays, the queue and a search of your library. Tern itself shows up as a playback device while a player is open.

![The Melody player in a Tern pane](../../docs/melody.webp)

```sh
tern plugin install github.com/KevinBonnoron/tern/plugins/melody
```

The plugin has both halves (host and window): install it on the machine that runs your panes.

## Requirements

- A Melody Manager session saved by the CLI: run `melody auth login` once. The plugin reads the server and the token from `~/.config/melody-manager/session.json` and picks up a new session on its own.
- To hear music in Tern: `mpv` and `nc` with Unix socket support (`nc -U`) on `PATH`. Without them the player still controls the other devices, and the device menu says what is missing.

## Use

**Open player** (<kbd>Ctrl</kbd>+<kbd>Alt</kbd>+<kbd>M</kbd>) opens the player as a floating pane, or shows the one already open. The player follows the playback in real time, whichever client changes it.

- The device menu at the left of the controls moves the playback to another device, or plays on several at once.
- The search opens over the pane. It filters the whole library as you type; an album opens to its tracks without playing them, with buttons to play it or queue it next.
- **Up next** lists the queue; picking a track skips to it.

| Key | In the player |
| --- | --- |
| <kbd>Space</kbd> | Play or pause |
| <kbd>N</kbd> / <kbd>P</kbd> | Next / previous track |
| <kbd>←</kbd> / <kbd>→</kbd> | Seek 10 s |
| <kbd>-</kbd> / <kbd>+</kbd> | Volume |
| <kbd>S</kbd> / <kbd>R</kbd> | Shuffle / repeat (off, all, one) |
| <kbd>D</kbd> | Device menu |
| <kbd>/</kbd> | Search |
| <kbd>Q</kbd> | Up next |
| <kbd>Enter</kbd> | Play the selected row, or open the selected album |
| <kbd>A</kbd> | Queue the selected result next |
| <kbd>Esc</kbd> | Back from an album, then close the search or the queue |

These work from any pane of the window:

| Key | Action |
| --- | --- |
| <kbd>Ctrl</kbd>+<kbd>Alt</kbd>+<kbd>M</kbd> | Open the player (`plugin.melody.open`) |
| <kbd>Ctrl</kbd>+<kbd>Alt</kbd>+<kbd>Space</kbd> | Play or pause (`plugin.melody.toggle`) |
| <kbd>Ctrl</kbd>+<kbd>Alt</kbd>+<kbd>N</kbd> | Next track (`plugin.melody.next`) |
| <kbd>Ctrl</kbd>+<kbd>Alt</kbd>+<kbd>P</kbd> | Previous track (`plugin.melody.previous`) |

Rebind them with the action names in `keybinds` of Tern's `settings.json`.

## Tern as a device

While at least one player pane is open, Tern registers with the server as a desktop device named `Tern · <hostname>` and plays through `mpv` when chosen. It keeps the same identity across restarts, so playback left on it comes back. Closing the last player pane stops `mpv` and removes the device.
