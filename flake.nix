{
  description = "Open GitHub pull requests from Chrome in Rex review tabs";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "aarch64-darwin"
        "x86_64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
      forAll = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});

      check =
        pkgs: name: tools: script:
        pkgs.runCommand name { nativeBuildInputs = tools; } ''
          cd ${self}
          ${script}
          touch $out
        '';
    in
    {
      packages = forAll (pkgs: {
        default = pkgs.callPackage ./package.nix { };
      });

      homeModules.default = import ./module.nix self;

      checks = forAll (pkgs: {
        package = self.packages.${pkgs.stdenv.hostPlatform.system}.default;

        test = check pkgs "rex-review-test" [ pkgs.python3 pkgs.lua5_1 ] ''
          python3 -m unittest discover --start-directory host
          lua test/review_test.lua review.lua
        '';

        lint =
          check pkgs "rex-review-lint"
            [
              pkgs.ruff
              pkgs.lua51Packages.luacheck
              pkgs.stylua
              pkgs.nixfmt
            ]
            ''
              ruff check --no-cache host
              ruff format --no-cache --check host
              luacheck review.lua test
              stylua --check review.lua test
              nixfmt --check *.nix
            '';
      });

      formatter = forAll (pkgs: pkgs.nixfmt);
    };
}
