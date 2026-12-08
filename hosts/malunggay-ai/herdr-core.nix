{ lib, stdenv, fetchurl }:

# herdr-core: the agent the Herdr iOS/desktop app starts on the remote host (`herdr-core serve`).
# It is not part of the `herdr` TUI in nixpkgs - the app needs this binary specifically, and it used
# to arrive by `curl | sh` into ~/.local/bin, which is unpinned and invisible to the system config.
#
# Pinning it here is safe rather than a fight: the upstream installer skips its own copy when
# `herdr-core` is already on PATH, so the app picks this one and stops writing to the home directory.
# The release is a static binary, so no patchelf/autoPatchelfHook is needed.
#
# Version and hash come from https://releases.herdr.dev/core/latest.json. To bump: read the new
# sha256 for linux-x86_64 there, update both attributes, rebuild.
stdenv.mkDerivation {
  pname = "herdr-core";
  version = "0.1.23";

  src = fetchurl {
    url = "https://releases.herdr.dev/core/0.1.23/herdr-core-linux-x86_64.tar.gz";
    hash = "sha256-wneaGD2NrlGD4Io0krf8sk6V1domOGQoNlqISpwCBm0=";
  };

  # The tarball keeps its files at the top level (no enclosing directory), so stdenv's unpacker,
  # which expects one, fails with "unpacker appears to have produced no directories". Unpack by hand
  # and treat the build root as the source root.
  dontBuild = true;
  dontConfigure = true;
  unpackPhase = ''tar xf "$src"'';
  sourceRoot = ".";

  installPhase = ''
    runHook preInstall
    install -Dm0755 herdr-core "$out/bin/herdr-core"
    # Upstream ships the same binary under two names; its installer links `hc` to it and the app's
    # prompts use `hc`, so both names resolve to this one file.
    ln -s herdr-core "$out/bin/hc"
    install -Dm0644 LICENSE "$out/share/doc/herdr-core/LICENSE"
    install -Dm0644 THIRD-PARTY-NOTICES "$out/share/doc/herdr-core/THIRD-PARTY-NOTICES"
    runHook postInstall
  '';

  meta = {
    description = "Herdr app core: runs programs and agents in terminals that stay alive";
    homepage = "https://herdr.dev";
    license = lib.licenses.asl20;
    platforms = [ "x86_64-linux" ];
    mainProgram = "herdr-core";
  };
}