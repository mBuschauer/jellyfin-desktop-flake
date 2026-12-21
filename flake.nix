{
  description = "Jellyfin Desktop Client (Rust + CEF + mpv)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    jellium-desktop-src = {
      url = "git+https://github.com/andrewrabert/jellium-desktop.git?submodules=1";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      jellium-desktop-src,
    }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      lib = pkgs.lib;

      cargoToml = fromTOML (builtins.readFile "${jellium-desktop-src}/src/Cargo.toml");

      # e.g. "20261109043837" -> "2026-11-09"
      srcDate =
        let
          d = jellium-desktop-src.lastModifiedDate;
        in
        "${builtins.substring 0 4 d}-${builtins.substring 4 2 d}-${builtins.substring 6 2 d}";
      appVersion = "${cargoToml.workspace.package.version}-unstable-${srcDate}";

      cefVersion =
        (lib.findFirst (p: p.name == "cef") (throw "cef not found in Cargo.lock")
          (fromTOML (builtins.readFile "${jellium-desktop-src}/src/Cargo.lock")).package
        ).version;

      cargoLock = {
        lockFile = "${jellium-desktop-src}/src/Cargo.lock";
        outputHashes = {
          "cryoglyph-0.1.0" = "sha256-u8HGmlBas91ydaGuXp+RIq8cMvR1TQtEnmRj3BJiYyg=";
          "iced_core-0.15.0-dev" = "sha256-E2glnDAdEHmnX3eius6cWm7eFo9l3PO7RgQDD42aJsA=";
          "cosmic-text-0.19.0" = "sha256-93zdZ04BRwQTKqsdwYtFOaQkOsTzp2Aq4VQhNwFE8cQ=";
          # "wl-proxy-0.1.2" = "sha256-8NMNPhBSW2gLXc9bwyg2kmHb12XIaV6b4PjM62xLldQ=";
        };
      };

      cef = pkgs.rustPlatform.buildRustPackage {
        pname = "jellium-desktop-cef";
        version = cefVersion;
        src = jellium-desktop-src;
        sourceRoot = "source";

        inherit cargoLock;

        nativeBuildInputs = with pkgs; [
          cacert
          pkg-config
          python3
        ];

        dontCargoBuild = true;
        dontCargoInstall = true;
        dontCargoUseSystemLibs = true;
        doCheck = false;

        postUnpack = ''
          ln -s src/Cargo.lock $sourceRoot/Cargo.lock
        '';

        buildPhase = ''
          # CA certs so the CEF download over HTTPS succeeds.
          export SSL_CERT_FILE="${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
          cargo xtask fetch-cef
        '';

        installPhase = ''
          mkdir -p $out
          cp -r .cache/cef/* $out/
        '';

        outputHashMode = "recursive";
        outputHashAlgo = "sha256";
        outputHash = "sha256-Nma3OWmhOYibqNNuet0LaQcGFRW58Ymk5cKZJ2cY6F8=";
      };

      mpv = pkgs.mpv-unwrapped.overrideAttrs (old: {
        pname = "jellium-desktop-mpv";
        src = jellium-desktop-src;
        sourceRoot = "source/third_party/mpv";
        postPatch =
          # Make upstream's now-stale substitution non-fatal instead of erroring.
          builtins.replaceStrings [ "--replace-fail" ] [ "--replace-quiet" ] (old.postPatch or "") + ''
            substituteInPlace meson.build \
              --replace-quiet "meson.build_options()" "'''"
          '';

        mesonFlags = (old.mesonFlags or [ ]) ++ [
          "-Dlibmpv=true"
          "-Dalsa=disabled"
        ];
        doCheck = false;
        doInstallCheck = false;
      });

      # mpv is multi-output
      #   libs live in `out`, headers + mpv.pc in `dev`
      #   xtask --external-mpv expects a single prefix with both lib/ and include/
      mpvPrefix = pkgs.symlinkJoin {
        name = "jellium-desktop-mpv-prefix-${mpv.version}";
        paths = [
          mpv
          mpv.dev
        ];
      };

      nativeBuildDeps = with pkgs; [
        pkg-config
        python3
        makeWrapper
        autoPatchelfHook
        rustPlatform.bindgenHook
      ];

      buildDeps = [
        pkgs.ffmpeg

        pkgs.wayland
        pkgs.libglvnd
        pkgs.libxcb
        pkgs.libxkbcommon
        pkgs.xcbutilcursor
        pkgs.systemd
        pkgs.mesa

        pkgs.alsa-lib
        pkgs.atk
        pkgs.at-spi2-core
        pkgs.at-spi2-atk
        pkgs.cairo
        pkgs.cups
        pkgs.dbus
        pkgs.expat
        pkgs.fontconfig
        pkgs.freetype
        pkgs.gdk-pixbuf
        pkgs.glib
        pkgs.gtk3
        pkgs.nspr
        pkgs.nss
        pkgs.pango
        pkgs.libX11
        pkgs.libXcomposite
        pkgs.libXdamage
        pkgs.libXext
        pkgs.libXfixes
        pkgs.libXi
        pkgs.libXrandr
        pkgs.libXrender
        pkgs.libXtst
        pkgs.xcbutil
        pkgs.xcbutilkeysyms

        mpv # uses defined mpv
      ];

      jellium-desktop = pkgs.rustPlatform.buildRustPackage {
        pname = "jellium-desktop";
        version = appVersion;
        src = jellium-desktop-src;
        sourceRoot = "source";

        inherit cargoLock;

        buildAndTestSubdir = "src";

        nativeBuildInputs = nativeBuildDeps;
        buildInputs = buildDeps;

        # The real build is driven by the project's xtask, not cargo directly.
        dontCargoBuild = true;
        dontCargoInstall = true;
        dontCargoUseSystemLibs = true;
        doCheck = false;

        CEF_PATH = "${cef}";
        EXTERNAL_MPV_DIR = "${mpvPrefix}";

        # Tell the linker where to find CEF's transitive dependencies at build time.
        NIX_LDFLAGS = "-rpath-link ${lib.makeLibraryPath buildDeps}";

        postUnpack = ''
          ln -s src/Cargo.lock $sourceRoot/Cargo.lock

          # `cargo xtask install` patches and strips CEF/mpv, so it needs writable
          # copies — the Nix store originals are read-only, which would otherwise
          # cause "Permission denied" (OS error 13).
          cp -rL ${cef} $NIX_BUILD_TOP/writable-cef
          chmod -R u+w $NIX_BUILD_TOP/writable-cef

          cp -rL ${mpvPrefix} $NIX_BUILD_TOP/writable-mpv
          chmod -R u+w $NIX_BUILD_TOP/writable-mpv
        '';

        buildPhase = ''
          runHook preBuild

          cargo xtask build \
            --external-cef "$NIX_BUILD_TOP/writable-cef" \
            --external-mpv "$NIX_BUILD_TOP/writable-mpv" \
            --no-kde-palette \
            --out build

          runHook postBuild
        '';

        installPhase = ''
          runHook preInstall

          # Let the project's xtask stage CEF, libmpv, and the binary.
          cargo xtask install \
            --external-cef "$NIX_BUILD_TOP/writable-cef" \
            --external-mpv "$NIX_BUILD_TOP/writable-mpv" \
            --no-kde-palette \
            --prefix "$out/opt/jellium-desktop"


          patchelf --set-rpath "\$ORIGIN" $out/opt/jellium-desktop/jellium-desktop

          # Symlink into /bin and wrap so the GPU drivers resolve at runtime.
          mkdir -p $out/bin
          # Temporary fix for "[Main] Wayland paint: glEGLImageTargetTexture2DOES failed (0x502)"
          # https://github.com/andrewrabert/jellium-desktop/issues/805
          makeWrapper $out/opt/jellium-desktop/jellium-desktop $out/bin/jellium-desktop \
            --add-flags "--platform-paint=gpu" \
            --prefix LD_LIBRARY_PATH : ${
              lib.makeLibraryPath [
                pkgs.libglvnd
                pkgs.mesa
              ]
            }
            
          # Desktop entry and icon.
          install -Dm644 resources/linux/net.nullsum.JelliumDesktop.svg \
            $out/share/icons/hicolor/scalable/apps/net.nullsum.JelliumDesktop.svg
          install -Dm644 resources/linux/net.nullsum.JelliumDesktop.desktop \
            $out/share/applications/net.nullsum.JelliumDesktop.desktop

          runHook postInstall
        '';

        meta = {
          description = "Jellium Desktop Client";
          homepage = "https://github.com/andrewrabert/jellium-desktop";
          license = lib.licenses.gpl2Only;
          platforms = [ "x86_64-linux" ];
          mainProgram = "jellium-desktop";
        };
      };
    in
    {
      packages.${system} = {
        default = jellium-desktop;
        inherit jellium-desktop cef mpv;
      };

      devShells.${system}.default = pkgs.mkShell {
        nativeBuildInputs =
          nativeBuildDeps
          ++ (with pkgs; [
            just
            git
            rustc
            cargo
          ]);
        buildInputs = buildDeps;

        CEF_PATH = "${cef}";
        EXTERNAL_MPV_DIR = "${mpvPrefix}";

        shellHook = ''
          echo "Jellyfin Desktop Dev Environment (Rust Edition)"
          echo "CEF is at: $CEF_PATH"
          echo "MPV is at: $EXTERNAL_MPV_DIR"
        '';
      };

      apps.${system}.default = {
        type = "app";
        program = lib.getExe jellium-desktop;
      };
    };
}
