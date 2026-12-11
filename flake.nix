{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-25.11";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils, ... }: flake-utils.lib.eachDefaultSystem (system:
    let
      pkgs = import nixpkgs { inherit system; };
      # The sumspec tool, with its dependencies from nixpkgs (prebuilt in
      # the binary cache). The tests run with cabal, not here.
      sumspec = pkgs.haskell.lib.justStaticExecutables
        (pkgs.haskell.lib.dontCheck
          (pkgs.haskellPackages.callCabal2nix "sumspec" ./. { }));
      sumspecWithGraphviz = pkgs.symlinkJoin {
        name = "sumspec";
        paths = [ sumspec ];
        nativeBuildInputs = [ pkgs.makeWrapper ];
        postBuild = ''
          wrapProgram "$out/bin/sumspec" --prefix PATH : ${pkgs.lib.makeBinPath [ pkgs.graphviz-nox ]}
        '';
      };
    in
    {
      packages.default = sumspecWithGraphviz;
      packages.unwrapped = sumspec;

      apps.default = flake-utils.lib.mkApp { drv = sumspecWithGraphviz; exePath = "/bin/sumspec"; };

      devShells = {
        default = pkgs.mkShell {
          name = "SumSpec";
          buildInputs = [
            pkgs.ghc
            pkgs.cabal-install
            pkgs.haskell-language-server
            pkgs.fourmolu
            # pkgs.zlib
            # pkgs.pkg-config
          ];
          shellHook = ''
            if [ -f ./.env ]; then
              source ./.env
            fi
          '';
        };

      };
    });
}
