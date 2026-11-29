# SPDX-FileCopyrightText: 2026 Claire Tam <claire2026t@posteo.net>
#
# SPDX-License-Identifier: GPL-3.0-only

{
  buildPkgs,
  targetPkgs,
  mac-bundler,
  source,
  mono,
  pname,
}:

let
  inherit (buildPkgs) lib;
  inherit (source) version releaseTag;

  sdkRoot = "${targetPkgs.apple-sdk_15}/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk";
  targetFlags = "-target x86_64-apple-darwin -mmacosx-version-min=15.0 -isysroot ${sdkRoot}";

  dxmtPrecompiled = buildPkgs.fetchzip {
    url = "https://github.com/3Shain/dxmt/releases/download/v0.80/dxmt-v0.80-builtin.tar.gz";
    hash = "sha256-Ckrb/7B3+COEfu3iaqsXK1q0L9KbwIsUmEegSNbiznQ=";
  };

  # Allow the Chromium/CEF GPU process to present into the browser's window.
  dxmt =
    buildPkgs.runCommand "dxmt-v0.80-cross-process" { nativeBuildInputs = [ buildPkgs.python3 ]; }
      ''
        cp -R ${dxmtPrecompiled} "$out"
        chmod -R u+w "$out"
        python3 ${./dxmt-cross-process.py} "$out"
      '';

  baseDeps = with targetPkgs; [
    freetype
    libpng
    zlib
    gnutls
    lcms2
    SDL2
    ffmpeg
    gst_all_1.gstreamer
    gst_all_1.gst-plugins-base
    glib
    pcre2
    libffi
    vulkan-loader
    moltenvk
  ];

  pluginDeps = with targetPkgs; [
    gst_all_1.gst-plugins-good
    gst_all_1.gst-plugins-bad
    gst_all_1.gst-plugins-ugly
    gst_all_1.gst-libav
    gmp
    p11-kit
    bzip2
    libidn2
    libtasn1
  ];
in
buildPkgs.stdenvNoCC.mkDerivation (finalAttrs: {
  inherit pname version;
  src = source;
  strictDeps = true;

  # These tools run natively on Apple Silicon. Wine's generated Intel tools
  # and configure probes run under Rosetta, using Intel SDK and library paths.
  nativeBuildInputs = with buildPkgs; [
    (lib.getBin llvmPackages.clang-unwrapped)
    flex
    m4
    bison
    pkg-config
    gnumake
    gettext
    (lib.getBin darwin.cctools)
    gawk
    # Clang needs the Mach-O linker before the ELF ld provided by LLVM binutils.
    (lib.getBin ld64)
    llvmPackages.bintools-unwrapped
  ];

  env = {
    CC = "clang";
    CXX = "clang++";
    i386_CC = "clang";
    i386_CXX = "clang++";
    i386_CFLAGS = "-march=nehalem -O2";
    i386_CXXFLAGS = "-march=nehalem -O2";
    x86_64_CC = "clang";
    x86_64_CXX = "clang++";
    x86_64_CFLAGS = "-march=x86-64-v2 -mtune=nehalem -O2";
    x86_64_CXXFLAGS = "-march=x86-64-v2 -mtune=nehalem -O2";
    MACOSX_DEPLOYMENT_TARGET = "15.0";
    SDKROOT = sdkRoot;
    PKG_CONFIG_LIBDIR = lib.makeSearchPathOutput "dev" "lib/pkgconfig" baseDeps;
    CFLAGS = targetFlags;
    LDFLAGS = "${targetFlags} -L${targetPkgs.moltenvk}/lib -L${targetPkgs.vulkan-loader}/lib -F${sdkRoot}/System/Library/Frameworks";
  };

  dontAddPrefix = true;
  configurePlatforms = [ ];
  configureFlags = [
    "--prefix=/usr/local"
    "--build=x86_64-apple-darwin"
    "--enable-archs=x86_64,i386"
    "--disable-winedbg"
    "--disable-tests"
    "--disable-winebth_sys"
    "--disable-win16"
    "--with-coreaudio"
    "--with-ffmpeg"
    "--with-freetype"
    "--with-gettext"
    "--with-gnutls"
    "--with-gstreamer"
    "--with-pthread"
    "--with-sdl"
    "--with-vulkan"
    "--without-alsa"
    "--without-capi"
    "--without-cups"
    "--without-dbus"
    "--without-fontconfig"
    "--without-gettextpo"
    "--without-gphoto"
    "--without-gssapi"
    "--without-hwloc"
    "--without-inotify"
    "--without-krb5"
    "--without-netapi"
    "--without-opencl"
    "--without-oss"
    "--without-pcap"
    "--without-pcsclite"
    "--without-pulse"
    "--without-sane"
    "--without-udev"
    "--without-unwind"
    "--without-usb"
    "--without-v4l2"
    "--without-wayland"
    "--without-x"
  ];

  preConfigure = ''
    monoVersion=$(sed -n 's/^#define MONO_VERSION "\(.*\)"$/\1/p' dlls/appwiz.cpl/addons.c)
    if [ "$monoVersion" != "${mono.version}" ]; then
      echo "Wine requires Mono $monoVersion, but the pinned version is ${mono.version}" >&2
      exit 1
    fi
  '';

  enableParallelBuilding = true;
  installTargets = [ "install-lib" ];
  preInstall = ''
    installFlagsArray+=("DESTDIR=$TMPDIR/wine-install")
  '';

  postInstall = ''
    mv "$TMPDIR/wine-install/usr/local"/{bin,lib,share} "$out/"

    wineLib="$out/lib/wine"
    cp -f "${dxmt}/x86_64-unix/winemetal.so" "$wineLib/x86_64-unix/"
    cp -f "${dxmt}/x86_64-windows/"*.dll "$wineLib/x86_64-windows/"
    cp -f "${dxmt}/i386-windows/"*.dll "$wineLib/i386-windows/"

    mkdir -p "$out/share/wine/mono"
    cp -R "${mono}/wine-mono-${mono.version}" "$out/share/wine/mono/"

    ${mac-bundler.lib.bundleLibs {
      pkgs = buildPkgs;
      targetPackages = baseDeps ++ pluginDeps;
      outPath = "$wineLib/x86_64-unix";
    }}
    ln -sfn libMoltenVK.dylib "$wineLib/x86_64-unix/libvulkan.1.dylib"
  '';

  # The bundled output is portable. The bundler already fixes up and checks
  # its Mach-O dependencies.
  dontFixup = true;

  passthru = {
    inherit releaseTag;
    configure = finalAttrs.finalPackage.overrideAttrs (previous: {
      pname = "${previous.pname}-configure";
      dontBuild = true;
      dontInstall = true;
      postInstall = "";
      postConfigure = ''touch "$out"'';
    });
  };

  meta = {
    description = "Wine WoW64 for macOS with bundled DXMT and Wine Mono";
    mainProgram = "wine";
    platforms = [ "aarch64-darwin" ];
  };
})
