# For tools that do not speak flakes (`nix-build -A default`, `nix-shell`): the
# flake's outputs, including colocated package modules, through flake-compat. Pinned here, not as a flake input; to
# bump it, `nix flake prefetch github:edolstra/flake-compat` gives the rev and hash.
(import (fetchTarball {
  url = "https://github.com/edolstra/flake-compat/archive/5edf11c44bc78a0d334f6334cdaf7d60d732daab.tar.gz";
  sha256 = "sha256-vNpUSpF5Nuw8xvDLj2KCwwksIbjua2LZCqhV1LNRDns=";
}) {src = ./.;})
.defaultNix
