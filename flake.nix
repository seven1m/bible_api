{
  description = "Bible API development shell";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/1e69be93f90631933f1b6cb823bc985c152d2575";

  outputs = { nixpkgs, ... }:
    {
      devShells = nixpkgs.lib.genAttrs [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ] (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in {
          default = pkgs.mkShell {
            packages = with pkgs; [
              ruby_3_4
              gnumake
              pkg-config
              libmysqlclient
              openssl
              zlib
            ];

            BUNDLE_BUILD__MYSQL2 = "--with-mysql-config=${pkgs.lib.getDev pkgs.libmysqlclient}/bin/mysql_config";
            SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";

            shellHook = ''
              export GEM_HOME="$PWD/.gem"
              export GEM_PATH="$GEM_HOME:${pkgs.ruby_3_4}/${pkgs.ruby_3_4.gemPath}"
              export PATH="$GEM_HOME/bin:$PATH"
            '';
          };
        });
    };
}
