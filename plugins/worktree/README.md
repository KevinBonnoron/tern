# Worktrees

```sh
tern plugin install github.com/KevinBonnoron/tern/plugins/worktree
```

With no configuration, Worktrees lists the current Git repository. It does not create a configuration file or run custom commands.

The header separates the repository title, status, and actions from the worktree list, in both the modal and the persistent panel.
Only the list scrolls when the rows no longer fit; the title, toolbar, and selected-worktree actions stay visible.
A right-hand gutter keeps the scrollbar clear of row backgrounds and statuses.

The first load shows placeholders for worktree rows and their action bar. Refresh keeps the previous list and actions visible until the new results arrive.

## Create a worktree

**New worktree** opens on **Existing branch**. Filter local and remote branches and select one to preview the checkout path. A checked-out branch stays visible with the path of its worktree but cannot be selected.

Use **New branch** to choose a base and enter a new name. An existing name is rejected without switching tabs. The repository and path preview apply to both modes.

## Group several repositories

Run **Worktrees: Configure worktree environments…** from the Tern command palette. It opens `environments.json` in the plugin's data directory on the host. Map an absolute path (or `~/…`) to an environment:

```json
{
  "environments": {
    "~/Workspaces/dev-environment": {
      "repos": ["front", "back", "admin"],
      "actions": [
        {
          "id": "switch",
          "label": "Switch",
          "icon": "swap",
          "command": ["./scripts/worktree", "switch", "{repo}", "{path}"],
          "cwd": "workspace",
          "refresh": true
        }
      ],
      "badges": [
        {
          "id": "active",
          "label": "Active",
          "tone": "success",
          "command": ["./scripts/worktree", "active-paths"]
        }
      ]
    }
  }
}
```

Only `repos` is required. Paths are relative to the environment directory; `.` includes the environment repo itself. The panel groups rows by repository in the listed order. **New worktree** defaults to the selected row's repo and lets you pick another one. **Refresh** reloads configuration and runs `git fetch --all --prune` for each configured checkout before listing it again. The background worktree poll is local only.

To share a configuration, optionally add `worktrees.json` at the environment root. Put only that environment's object (`repos`, `actions`, `badges`) in the file, with no `environments` wrapper. Worktrees searches upwards from the starting directory or the primary checkout. A matching user entry takes precedence over repository files. Set a user entry to `false` to ignore the shared configuration for that directory.

## Add actions and badges

An action adds a button to the selected worktree's action bar. `id` is unique within `actions` (or `badges`); `label` is the visible text. Use one of:

- `command`: an executable and its arguments, passed directly without a shell. `cwd` is `workspace` by default, or `repo` (primary checkout) or `worktree`. Pass variables as arguments, not as shell source. An explicitly relative executable such as `./scripts/worktree` is resolved from `cwd`.
- `link`: a URL handed to Tern, for example `devenv://switch?repo={repo}&path={path}`. Another Tern plugin can handle the scheme. Variable values are percent-encoded.

Action placeholders: `{path}` (worktree path), `{branch}` (empty for detached HEAD), `{name}` (worktree directory name derived from the branch), `{repo}` (repo name), `{root}` (primary checkout path), `{workspace}` (environment directory). With `refresh: true`, a successful command reloads the local list and badges without fetching. For links the reload happens after dispatch; Tern cannot wait for the other plugin to finish.

A badge command runs in the environment directory and can use `{workspace}`. Print one absolute worktree path per line to mark the matching rows; send diagnostics to stderr. Once approved, badges run when opening the environment, on Refresh, and after actions that request a reload. They do not run on the background poll.

Commands and links need explicit approval, even in user configuration. The approval dialog shows the target and its source; a changed definition requires new approval. Approvals cover the definition, not the contents of the executable or script. Only approve programs you trust to keep running as their files change. To suppress shared commands, use a user entry that lists only `repos`, or set the entry to `false`.
