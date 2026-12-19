# Tern plugins

Plugins for the Tern terminal. Each one lives in its own folder under `plugins/` and installs on its own.

## Melody

A player for [Melody Manager](https://github.com/KevinBonnoron/melody-manager): the playing track and its cover, the controls, the volume, the device it plays on, the queue and a search of your library. Tern itself becomes a playback device while the player is open.

![The Melody player in a Tern pane](docs/melody.webp)

```sh
tern plugin install github.com/KevinBonnoron/tern/plugins/melody
```

Run `melody auth login` once first, then <kbd>Ctrl</kbd>+<kbd>Alt</kbd>+<kbd>M</kbd> opens the player. Details in [plugins/melody](plugins/melody).

## Worktrees

Browse and drive a Git repository's worktrees, or several repositories grouped as one environment, with your own actions and badges.

```sh
tern plugin install github.com/KevinBonnoron/tern/plugins/worktree
```

Details in [plugins/worktree](plugins/worktree).

## Hacking on a plugin

Link the folder instead of installing it, then reload after each change:

```sh
tern plugin link plugins/<name>
tern plugin reload <name>
```

`tern plugin types` writes the `tern.d.luau` API definitions for your editor; the file is ignored by Git.
