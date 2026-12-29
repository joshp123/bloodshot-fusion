{ pkgs, inputs, ... }:
let
  blood = pkgs.stdenvNoCC.mkDerivation {
    pname = "blood";
    version = "0.0.26";
    src = pkgs.fetchurl {
      url = "https://github.com/anomalyco/blood/releases/download/v0.0.26/blood-0.0.26-macos-arm64.tar.gz";
      hash = "sha256-0FepiXMal11o2jIqXO5Ua3Lf9aBVOumn3wvzzb4r8Cg=";
    };
    sourceRoot = ".";
    dontFixup = true;
    installPhase = "mkdir -p $out/bin && cp -R . $out/toolchain && ln -s $out/toolchain/blood $out/bin/blood";
  };
  # Bloodshot lists its C/ObjC sources from its checkout root; stage it under bloodshot/ with matching pkg/.
  bloodshot = pkgs.runCommand "bloodshot" { } ''
    mkdir -p $out
    cp -R ${inputs.bloodshot-src}/src $out/src
    cp -R ${inputs.blood-src}/pkg $out/pkg
    chmod -R u+w $out
    sed -i '/batches: \[/,$ s#"src/#"bloodshot/src/#g' $out/src/package.blood
  '';
in
{
  packages = [ blood pkgs.ffmpeg pkgs.jq ];
  # Bloodshot uses macOS Metal and CoreText, so compile with Apple's system toolchain.
  stdenv = pkgs.stdenvNoCC;
  apple.sdk = null;
  env.BLOOD_CC = "/usr/bin/clang";
  env.BLOOD_STD_STORE = "${blood}/toolchain/std-store";
  tasks."bloodshot:install" = {
    exec = "${pkgs.rsync}/bin/rsync -a --checksum --delete --chmod=u+w ${bloodshot}/ bloodshot/";
    before = [ "devenv:enterShell" ];
  };
}
