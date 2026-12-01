# Rex Review

A Chrome extension that opens the GitHub pull request in the current tab in a [Rex](https://www.superlogical.com/rex) review tab. The tab has the pull request checked out, with the panes you configure: by default, [Hunk](https://github.com/modem-dev/hunk) on the diff, Claude Code reviewing it, and a shell.

Click the extension's button, or press Alt+Shift+R, on any `github.com/<owner>/<repo>/pull/<number>` page.

## How it works

```
Chrome extension ──native messaging──▶ rex-review-host ──rex do──▶ review.lua ──▶ Rex
 (extension/)                          (host/)                     (review.lua)
```

1. **The extension** reads the owner, repository and number from the tab's URL. It sends them to the native messaging host `rex_review`. The button's badge shows progress, and its tooltip shows the result or the error.
2. **The native messaging host** is a small Python program that Chrome starts for each click. It adds your settings from the JSON file that `REX_REVIEW_CONFIG` names, and runs `rex do review.lua --args <json>`.
3. **review.lua** does the work:
   1. It finds your local clone, and runs `gh pr view` to get the pull request's branches.
   2. It fetches both branches from `origin`. It takes the head commit and the fork point that GitHub diffs it against.
   3. It checks the head commit out in a new jj workspace, or a git worktree for a plain git clone. A checkout that exists stays as it is.
   4. It opens a tab labelled `<owner>/<repo>#<number>` in the review session, with your layout. If that tab is open already, it uses that tab.
   5. It brings the tab to the front in Rex, unless you turned that off. See [Open tabs in the background](#open-tabs-in-the-background).

## Install with Nix

Add the flake to your inputs and import the home-manager module:

```nix
{
  inputs.rex-review = {
    url = "github:ecdobry/rex-review";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  # In your home-manager configuration:
  imports = [ inputs.rex-review.homeModules.default ];

  programs.rex-review = {
    enable = true;
    repository = "~/src/github.com/{owner}/{repo}";
  };
}
```

After you rebuild:

1. Open `chrome://extensions` and turn on **Developer mode**.
2. Click **Load unpacked** and select `~/.local/share/rex-review/extension`. You do this once. The directory's files follow each rebuild, so click the extension's reload button after an update.
3. Run `gh auth login` if `gh` isn't logged in.
4. In Rex.app, turn on **Remote Control** under **Settings › General**, so the app can switch to the new tab. Without it, the tab opens in the review session, and the extension's tooltip warns you.

### Open tabs in the background

Right-click the extension's button and clear **Bring the review tab to the front in Rex**. Each click then opens or reuses the tab, but Rex stays where it is, and Remote Control isn't needed. Select the item again to switch it back on. Chrome keeps the choice across restarts.

The module supports macOS and Google Chrome only.

## Configure

| Option | Default | Description |
| --- | --- | --- |
| `repository` | required | Where your clone of each repository is. Its `origin` remote must be GitHub. |
| `checkout` | `$XDG_DATA_HOME/rex-review/checkouts/{owner}/{repo}/{number}` | Where each pull request's checkout goes. It must be an absolute path or start with `~/`. |
| `session` | `"review"` | The label of the Rex session that holds review tabs. |
| `prompt` | Asks Claude Code to walk you through the diff in Hunk | Text that layout commands get as `{prompt}`. |
| `layout` | Hunk, with Claude Code above a shell | The tab's panes. See [Layout](#layout). |
| `runtimePackages` | `[ jujutsu git gh ]` | Programs on review.lua's PATH. |
| `rex` | The CLI inside Rex.app | Path to the `rex` CLI. |

### Placeholders

Settings take these placeholders. A placeholder that a setting doesn't take fails before anything changes.

| Placeholder | Value | Taken by |
| --- | --- | --- |
| `{owner}`, `{repo}`, `{number}` | The pull request | All settings |
| `{path}` | The checkout | `prompt`, `layout` |
| `{head}` | The pull request's head commit | `prompt`, `layout` |
| `{base}` | The commit GitHub diffs the pull request against | `prompt`, `layout` |
| `{prompt}` | The filled-in `prompt` | `layout` |

### Layout

A layout is a tree of nodes. A `pane` node is a terminal that starts in the checkout. It runs `command`, or a shell when there's no command. A `split` node puts two nodes side by side:

- `direction = "horizontal"` puts `before` left of `after`.
- `direction = "vertical"` puts `before` on top.
- `ratio` is the share that `before` gets, 0.5 by default.

The first pane gets focus. For example, `git diff` on the left and Codex on the right:

```nix
programs.rex-review.layout.split = {
  direction = "horizontal";
  ratio = 0.6;
  before.pane = {
    label = "diff";
    command = [ "sh" "-c" "git diff {base} {head}; exec $SHELL" ];
  };
  after.pane = {
    label = "codex";
    command = [ "codex" "{prompt}" ];
  };
};
```

The Rex server runs pane commands, so use programs on the server's PATH, or give absolute paths.

## Install without Nix

To install by hand:

1. Load `extension/` unpacked in Chrome. Its `key` gives it the ID `kjbaoanldejiailoddkekcobjlgimdgj`.
2. Write a config file:

   ```json
   {
     "rex": "/path/to/rex",
     "script": "/path/to/rex-review/review.lua",
     "settings": {
       "repository": "~/src/{owner}/{repo}",
       "checkout": "~/reviews/{owner}/{repo}/{number}",
       "session": "review",
       "prompt": "Review {owner}/{repo}#{number} with me.",
       "layout": { "pane": { "label": "agent", "command": ["claude", "{prompt}"] } }
     }
   }
   ```

3. Write an executable wrapper that sets `REX_REVIEW_CONFIG` to the config file, puts `gh` and `jj` or `git` on `PATH`, and runs `host/rex_review_host.py`. Chrome starts the host with launchd's minimal PATH.
4. Save this as `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/rex_review.json`:

   ```json
   {
     "name": "rex_review",
     "description": "Opens GitHub pull requests in Rex review tabs",
     "path": "/absolute/path/to/your/wrapper",
     "type": "stdio",
     "allowed_origins": ["chrome-extension://kjbaoanldejiailoddkekcobjlgimdgj/"]
   }
   ```

## Limits

- Pull requests from forks fail, because review.lua fetches only from `origin`.
- An existing checkout isn't moved to the pull request's new head. The diff command still gets the new `{base}` and `{head}`. To start over, delete the checkout's directory. The next click makes a new checkout there.
- Each repository needs a local clone at `repository`. review.lua doesn't clone.

## Develop

```sh
nix flake check   # Python and Lua tests, ruff, luacheck, stylua and nixfmt
nix fmt           # Format the Nix files
```

`test/review_test.lua` runs review.lua against a fake `rex` table. `host/test_rex_review_host.py` runs the host against a fake `rex` CLI.
