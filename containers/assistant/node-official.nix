# Node.js officiel (binaire nodejs.org) pour DSH : l'addon natif
# node-addon-require-builtin de DSH 0.3.0-rc.4 échoue sur le build Node de
# nixpkgs (« x64 sysv getter is not a recognized this->field accessor ») ;
# le binaire officiel 24.22.3, patché pour NixOS, fonctionne avec l'addon.
{ pkgs }:

pkgs.stdenvNoCC.mkDerivation rec {
  pname = "nodejs-official";
  version = "24.22.3";

  src = pkgs.fetchurl {
    url = "https://nodejs.org/dist/v${version}/node-v${version}-linux-x64.tar.xz";
    hash = "sha256-TysXWm1TpcYXqA26JnYjigaIzvKMbaTro1x9hE5m/Ps=";
  };

  nativeBuildInputs = with pkgs; [ autoPatchelfHook xz gnutar ];
  buildInputs = with pkgs; [ stdenv.cc.cc.lib zlib ];

  dontUnpack = true;
  dontStrip = true;

  installPhase = ''
    runHook preInstall
    tar -xJf "$src"
    install -Dm755 "node-v${version}-linux-x64/bin/node" "$out/bin/node"
    runHook postInstall
  '';
}
