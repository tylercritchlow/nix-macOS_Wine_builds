# SPDX-FileCopyrightText: 2026 Claire Tam <claire2026t@posteo.net>
#
# SPDX-License-Identifier: GPL-3.0-only

# Pinned source and Mono trees, fetched by builders through fixed-output derivations.
{ pkgs }:

let
  pins = builtins.fromJSON (builtins.readFile ../_sources/generated.json);

  fetch =
    { src, ... }:
    let
      fetcher = if src.type == "tarball" then pkgs.fetchzip else pkgs.fetchurl;
    in
    fetcher {
      inherit (src) url;
      hash = src.sha256;
    };

  mkSourceTree =
    releaseTag: pin: script:
    pkgs.runCommand "wine-source-${releaseTag}"
      {
        nativeBuildInputs = [ pkgs.pigz ];
        passthru = {
          inherit releaseTag;
          inherit (pin) version;
        };
      }
      ''
        ${script}
        echo "${releaseTag}" > "$out/WINE_FLAVOUR"
      '';

  mkMono =
    pin:
    pkgs.runCommand "wine-mono-${pin.version}"
      {
        passthru = { inherit (pin) version; };
      }
      ''
        mkdir -p "$out"
        cp -R ${fetch pin} "$out/wine-mono-${pin.version}"
      '';
in
{
  # CrossOver ships one big tarball with Wine under sources/wine
  source-crossover =
    let
      pin = pins.crossover-source;
    in
    mkSourceTree "cx-${pin.version}" pin ''
      mkdir -p "$out"
      tar -I pigz -xf ${fetch pin} -C "$out" --strip-components=2 sources/wine
    '';

  # Wine Mono per source fork, laid out as Wine's share/wine/mono expects.
  mono-latest = mkMono pins.wine-mono-latest;
  mono-crossover = mkMono pins.wine-mono-crossover;

  # Newest WineHQ release tag, already unpacked by fetchzip
  # Patches in patches/wine-latest/ are applied in name order (see each file's header)
  source-latest =
    let
      pin = pins.wine-latest;
    in
    mkSourceTree "wine-${pin.version}" pin ''
      cp -R ${fetch pin} "$out"
      chmod -R u+w "$out"
      for p in ${../patches/wine-latest}/*.patch; do
        echo "applying $(basename "$p")"
        ${pkgs.patch}/bin/patch -d "$out" -p1 --forward --batch < "$p"
      done
    '';
}
