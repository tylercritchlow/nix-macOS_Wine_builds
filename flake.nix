# SPDX-FileCopyrightText: 2026 Claire Tam <claire2026t@posteo.net>
#
# SPDX-License-Identifier: GPL-3.0-only

{
  inputs = {
    nixpkgs.url = "git+https://github.com/NixOS/nixpkgs?shallow=1&ref=nixos-unstable";
    nixpkgs-darwin.url = "git+https://github.com/NixOS/nixpkgs?shallow=1&ref=nixpkgs-26.05-darwin";

    mac-bundler = {
      url = "path:./nix-dylibbundler";
      inputs.nixpkgs.follows = "nixpkgs-darwin";
    };

    git-hooks = {
      url = "github:cachix/git-hooks.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      nixpkgs,
      nixpkgs-darwin,
      mac-bundler,
      git-hooks,
      self,
    }:
    let
      # Linux runners maintain the source pins; Wine builds on Apple Silicon.
      systems = [
        "aarch64-darwin"
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
    in
    {
      # Expose the hooks as flake checks so `nix flake check` works naturally
      checks = forAllSystems (
        system:
        let
          buildPkgs = import nixpkgs { inherit system; };
        in
        {
          pre-commit-check = git-hooks.lib.${system}.run {
            src = ./.;
            hooks = {
              nixfmt.enable = true;

              actionlint.enable = true;

              rumdl = {
                enable = true;
                name = "Markdown Lint Check (rumdl)";
                entry = "${buildPkgs.rumdl}/bin/rumdl check";
                types = [ "markdown" ];
                pass_filenames = false;
              };

              reuse = {
                enable = true;
                name = "SPDX License Check";
                entry = "${buildPkgs.reuse}/bin/reuse lint";
                pass_filenames = false;
              };
            };
          };
        }
      );

      packages = forAllSystems (
        system:
        let
          buildPkgs = import nixpkgs { inherit system; };
          targetPkgs = import nixpkgs-darwin { system = "x86_64-darwin"; };
          sources = import ./nix/sources.nix { pkgs = buildPkgs; };
          wine = import ./nix/wine.nix {
            inherit buildPkgs targetPkgs mac-bundler;
            pname = "wine";
            source = sources.source-latest;
            mono = sources.mono-latest;
          };
          wine-crossover = import ./nix/wine.nix {
            inherit buildPkgs targetPkgs mac-bundler;
            pname = "wine-crossover";
            source = sources.source-crossover;
            mono = sources.mono-crossover;
          };
          archive =
            package:
            let
              inherit (package) releaseTag;
            in
            buildPkgs.runCommand "${releaseTag}.zip" { nativeBuildInputs = [ buildPkgs.zip ]; } ''
              export TZ=UTC LC_ALL=C
              mkdir -p ${releaseTag}/usr
              cp -R ${package} ${releaseTag}/usr/local
              find ${releaseTag} -exec touch -h -t 198001010000 {} +
              find ${releaseTag} -print | sort | zip -q -X -y "$out" -@
            '';
        in
        sources
        // buildPkgs.lib.optionalAttrs (system == "aarch64-darwin") {
          inherit wine wine-crossover;
          default = wine;
          wine-archive = archive wine;
          wine-crossover-archive = archive wine-crossover;
        }
      );

      devShells = forAllSystems (
        system:
        let
          buildPkgs = import nixpkgs { inherit system; };
        in
        {
          default = buildPkgs.mkShellNoCC {
            name = "wine-maintenance";
            packages = with buildPkgs; [
              coreutils
              curl
              git
              nvfetcher
              python3
              unzip
            ];
          };
          lint = buildPkgs.mkShellNoCC {
            inherit (self.checks.${system}.pre-commit-check) shellHook;
            packages = self.checks.${system}.pre-commit-check.enabledPackages;
          };
        }
      );
    };
}
