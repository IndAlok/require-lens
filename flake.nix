{
  description = "Lua module-resolution diagnostics";

  inputs.nixpkgs.url =
    "github:NixOS/nixpkgs/b6018f87da91d19d0ab4cf979885689b469cdd41";

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
      packagesFor = system:
        let
          pkgs = import nixpkgs { inherit system; };
          lua = pkgs.lua5_4;
          luarocks = lua.pkgs.luarocks_bootstrap;
          toolPath = pkgs.lib.makeBinPath [
            pkgs.binutils
            pkgs.coreutils
            pkgs.gawk
            pkgs.gnugrep
            pkgs.gnused
            pkgs.python3
          ];
          fixture = pkgs.runCommand "require-lens-nix-fixture" { } ''
            mkdir -p "$out/lua"
            cat > "$out/lua/nix_root.lua" <<'LUA'
            local child = require("nix_child")
            local marker = os.getenv("REQUIRE_LENS_FIXTURE_MARKER")
            if marker then
              local file = assert(io.open(marker, "w"))
              file:close()
            end
            return child
            LUA
            cat > "$out/lua/nix_child.lua" <<'LUA'
            return "nix child"
            LUA
          '';
          require-lens = pkgs.stdenvNoCC.mkDerivation {
            pname = "require-lens";
            version = builtins.replaceStrings [ "\n" ] [ "" ]
              (builtins.readFile ./VERSION);
            src = self;
            strictDeps = true;
            nativeBuildInputs = [
              pkgs.binutils
              pkgs.coreutils
              pkgs.gawk
              pkgs.gnugrep
              pkgs.gnused
              pkgs.findutils
              pkgs.gnumake
              pkgs.lua5_4
              pkgs.makeWrapper
              pkgs.python3
            ];
            dontConfigure = true;
            buildPhase = ''
              runHook preBuild
              LUA=${lua}/bin/lua bash tools/bundle.sh
              runHook postBuild
            '';
            installPhase = ''
              runHook preInstall
              bash tools/install.sh install "$out"
              runHook postInstall
            '';
            postInstall = ''
              patchShebangs "$out/bin/require-lens"
              wrapProgram "$out/bin/require-lens" \
                --set PATH ${toolPath} \
                --set REQUIRE_LENS_TOOL_PATH ${toolPath}
            '';
            doInstallCheck = true;
            nativeInstallCheckInputs = [
              pkgs.findutils
              pkgs.python3
              pkgs.unzip
              pkgs.which
              lua
              luarocks
            ];
            installCheckPhase = ''
              runHook preInstallCheck
              report="$TMPDIR/report.json"
              marker="$TMPDIR/module-body-ran"
              LUA_PATH="${fixture}/lua/?.lua;;" \
                LUA_CPATH="" \
                REQUIRE_LENS_FIXTURE_MARKER="$marker" \
                "$out/bin/require-lens" \
                  --lua ${lua}/bin/lua --format json \
                  --dependency-graph-depth 2 nix_root > "$report"
              python3 - "$report" "$marker" "${fixture}/lua" <<'PYTHON'
              import json
              import pathlib
              import sys

              report_path, marker_path, fixture_path = sys.argv[1:]
              report = json.loads(pathlib.Path(report_path).read_text())
              assert report["schema_version"] == 4
              assert report["outcome"] == "located"
              assert report["module"] == "nix_root"
              graph = report["dependency_graph"]
              nodes = graph["nodes"]
              assert [node["module"] for node in nodes] == ["nix_root", "nix_child"]
              for node, name in zip(nodes, ("nix_root", "nix_child")):
                  assert node["selected"]["path"] == str(
                      pathlib.Path(fixture_path) / f"{name}.lua"
                  )
              assert graph["complete"] is False
              assert not pathlib.Path(marker_path).exists()
              PYTHON
              cat > "$TMPDIR/export-snapshot.lua" <<'LUA'
              local rl = dofile(arg[1])
              io.write(assert(rl.snapshot_json()))
              LUA
              ${lua}/bin/lua -- "$TMPDIR/export-snapshot.lua" \
                "$out/share/require-lens/diagnostics.lua" > "$TMPDIR/before.json"
              python3 - "$TMPDIR/before.json" "$TMPDIR/after.json" <<'PYTHON'
              import json
              import sys

              with open(sys.argv[1], encoding="utf-8") as source:
                  snapshot = json.load(source)
              snapshot["package"]["path"] += ";nix-check/?.lua"
              with open(sys.argv[2], "w", encoding="utf-8") as output:
                  json.dump(snapshot, output)
              PYTHON
              status=0
              LUA_INIT="local f=assert(io.open('$TMPDIR/init-ran','w')); f:close()" \
                "$out/bin/require-lens" --lua ${lua}/bin/lua \
                  --compare-snapshots "$TMPDIR/before.json" "$TMPDIR/after.json" \
                  --format json --redact > "$TMPDIR/comparison.json" || status=$?
              test "$status" -eq 1
              python3 - "$TMPDIR/comparison.json" <<'PYTHON'
              import json
              import pathlib
              import sys

              report = json.loads(pathlib.Path(sys.argv[1]).read_text())
              assert report["operation"] == "compare-snapshots"
              assert report["outcome"] == "different"
              assert report["redacted"] is True
              PYTHON
              test ! -e "$TMPDIR/init-ran"
              REQUIRE_LENS_TEST_LAUNCHER="$out/bin/require-lens" \
                python3 "$src/tests/luarocks/test_luarocks.py" \
                --lua ${lua}/bin/lua \
                --luarocks ${luarocks}/bin/luarocks \
                --luarocks-share ${luarocks}/share/lua/5.4 \
                --repo "$PWD"
              runHook postInstallCheck
            '';
            meta = {
              description = "Explain Lua module lookup and inspect static loading evidence";
              mainProgram = "require-lens";
              platforms = systems;
              license = pkgs.lib.licenses.mit;
            };
          };
        in {
          default = require-lens;
          require-lens = require-lens;
          devShell = pkgs.mkShell {
            packages = with pkgs; [
              actionlint
              binutils
              coreutils
              curl
              gcc
              gawk
              gnugrep
              gnused
              findutils
              gnumake
              gnutar
              gzip
              lua5_4
              lua5_4.pkgs.luarocks_bootstrap
              python3
              shellcheck
              unzip
              which
            ];
          };
        };
    in {
      packages = forAllSystems (system: {
        default = (packagesFor system).default;
        require-lens = (packagesFor system).require-lens;
      });
      checks = forAllSystems (system: {
        package = (packagesFor system).default;
      });
      devShells = forAllSystems (system: {
        default = (packagesFor system).devShell;
      });
    };
}
