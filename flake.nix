{
  description = "blog";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  outputs = { nixpkgs, ... }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f system);
    in
    {
      devShells = forAllSystems (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          default = pkgs.mkShell {
            name = "blog-dev";
            packages = [
              pkgs.zig_0_17
              pkgs.zls_0_17
              pkgs.lua-language-server
            ];

            shellHook = ''
              echo "blog dev shell — $(zig version)"
            '';
          };
        }
      );
    };
}
