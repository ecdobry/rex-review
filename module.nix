self:
{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (lib)
    literalExpression
    makeBinPath
    mkEnableOption
    mkIf
    mkOption
    types
    ;

  cfg = config.programs.rex-review;

  # background.js sends to this host name.
  hostName = "io.github.ecdobry.rex_review";

  # Chrome derives this ID from the `key` in extension/manifest.json.
  extensionId = "kjbaoanldejiailoddkekcobjlgimdgj";

  configFile = pkgs.writeText "rex-review.json" (
    builtins.toJSON {
      inherit (cfg) rex;
      script = "${cfg.package}/share/rex-review/review.lua";
      settings = {
        inherit (cfg)
          repository
          checkout
          session
          prompt
          layout
          ;
      };
    }
  );

  # Chrome starts the host with launchd's PATH, which has none of the programs review.lua runs.
  host = pkgs.writeShellScript "rex-review-host" ''
    export REX_REVIEW_CONFIG=${configFile}
    export PATH=${makeBinPath cfg.runtimePackages}''${PATH:+:$PATH}
    exec ${lib.getExe cfg.package} "$@"
  '';
in
{
  options.programs.rex-review = {
    enable = mkEnableOption "the Review in Rex Chrome extension and its native messaging host";

    package = mkOption {
      type = types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
      defaultText = literalExpression "rex-review.packages.\${system}.default";
      description = "The rex-review package.";
    };

    rex = mkOption {
      type = types.str;
      default = "${config.home.homeDirectory}/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex";
      defaultText = literalExpression ''"''${config.home.homeDirectory}/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"'';
      description = "Path to the rex CLI. The default is the one Rex.app installs.";
    };

    runtimePackages = mkOption {
      type = types.listOf types.package;
      default = with pkgs; [
        jujutsu
        git
        gh
      ];
      defaultText = literalExpression "with pkgs; [ jujutsu git gh ]";
      description = ''
        Packages on the PATH of the review script, which runs `gh` and `jj` or `git`. `gh` must
        be logged in.
      '';
    };

    repository = mkOption {
      type = types.str;
      example = "~/src/github.com/{owner}/{repo}";
      description = ''
        Where the local clone of each GitHub repository is, with GitHub as its `origin` remote.
        Takes {owner}, {repo} and {number}. A clone with a .jj directory gets a jj workspace for
        each pull request, and any other git clone gets a git worktree.
      '';
    };

    checkout = mkOption {
      type = types.str;
      default = "${config.xdg.dataHome}/rex-review/checkouts/{owner}/{repo}/{number}";
      defaultText = literalExpression ''"''${config.xdg.dataHome}/rex-review/checkouts/{owner}/{repo}/{number}"'';
      description = ''
        Where each pull request's jj workspace or git worktree goes. Takes {owner}, {repo} and
        {number}. A checkout that exists is opened as it is.
      '';
    };

    session = mkOption {
      type = types.str;
      default = "review";
      description = "The label of the Rex session that holds the review tabs.";
    };

    prompt = mkOption {
      type = types.str;
      default = builtins.concatStringsSep " " [
        "Review pull request {owner}/{repo}#{number} with me."
        "Hunk shows its diff in the pane beside you: select it with `--repo {path}`."
        "Use the hunk-review skill to walk me through the changes in Hunk:"
        "read the PR description with `gh pr view`,"
        "then steer my view and leave notes on what matters."
        "If `hunk session get` finds no session yet, wait a few seconds and try again."
      ];
      description = ''
        Text that layout commands get as {prompt}, such as the first message to an agent. Takes
        {owner}, {repo}, {number}, {path}, {base} and {head}.
      '';
    };

    layout = mkOption {
      type = (pkgs.formats.json { }).type;
      default = {
        split = {
          direction = "horizontal";
          before.pane = {
            label = "hunk";
            command = [
              "hunk"
              "diff"
              "{base}"
              "{head}"
            ];
          };
          after.split = {
            direction = "vertical";
            ratio = 0.7;
            before.pane = {
              label = "claude";
              command = [
                "claude"
                "{prompt}"
              ];
            };
            after.pane.label = "shell";
          };
        };
      };
      description = ''
        The panes of a review tab, as a tree of nodes. A node is one of:

        - `{ pane = { label; command; }; }`: a terminal in the checkout. `command` is a list of
          arguments, and each takes {owner}, {repo}, {number}, {path}, {base}, {head} and
          {prompt}. Without `command`, the pane runs a shell.
        - `{ split = { direction; ratio; before; after; }; }`: two nodes side by side.
          `direction` is "horizontal" to put `before` left of `after`, or "vertical" to put it
          on top. `ratio` is the share `before` gets, 0.5 by default.

        The first pane gets focus. {base} is the commit GitHub diffs the pull request against,
        {head} the pull request's head commit, and {path} the checkout.
      '';
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = pkgs.stdenv.hostPlatform.isDarwin;
        message = "programs.rex-review installs Chrome's macOS native messaging host only.";
      }
    ];

    # Load this directory once in chrome://extensions with "Load unpacked". It's recursive, so
    # Chrome keeps a real directory whose files follow each rebuild.
    xdg.dataFile."rex-review/extension" = {
      source = "${cfg.package}/share/rex-review/extension";
      recursive = true;
    };

    home.file."Library/Application Support/Google/Chrome/NativeMessagingHosts/${hostName}.json".text =
      builtins.toJSON
        {
          name = hostName;
          description = "Opens GitHub pull requests in Rex review tabs";
          path = "${host}";
          type = "stdio";
          allowed_origins = [ "chrome-extension://${extensionId}/" ];
        };
  };
}
