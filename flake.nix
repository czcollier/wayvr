{
  description = "Persistent High-Performance WayVR Development Shell";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    utils.url = "github:numtide/flake-utils";
    main-env.url = "path:/home/czcollier/.config/home-manager";
  };

  outputs = { self, nixpkgs, utils, main-env, ... }:
    utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs { inherit system; };

        # Root cause of the "can't find crate for `vulkano_shaders`" error
        # ─────────────────────────────────────────────────────────────────
        # Nixpkgs' shaderc package ships a libshaderc_combined.a that is NOT
        # truly self-contained. It wraps libshaderc but leaves glslang and
        # SPIRV-Tools symbols as externally-undefined references (because in
        # the Nix ecosystem those libraries are installed separately as shared
        # objects, not bundled into the .a).
        #
        # When cargo links the vulkano-shaders proc-macro (.so), it pulls in
        # libshaderc_combined.a but ends up with dozens of unresolved glslang/
        # spv* symbols in the .so. When rustc later dlopen()'s the proc-macro,
        # the dynamic linker rejects it with "undefined symbol: _ZN7glslang…",
        # which Rust reports as the confusing "can't find crate for
        # `vulkano_shaders`" error (E0463).
        #
        # Fix strategy
        # ────────────
        # We use a patchelf-based post-link hook injected via a custom linker
        # wrapper script. The wrapper:
        #   1. Invokes the real linker normally.
        #   2. If the output is a proc-macro .so (detected by the -o flag
        #      matching "*libvulkano_shaders*.so"), runs patchelf to add
        #      DT_NEEDED: libglslang.so and the correct RPATH.
        #   3. The glslang .so lib dir is baked into LD_LIBRARY_PATH so that
        #      rustc can dlopen the proc-macro at compile time.
        #
        # This is preferable to RUSTFLAGS "-l glslang" (which only adds the
        # dependency on the crate being compiled, not on the proc-macro itself)
        # and to deleting the cached artifact on every shell entry (which only
        # fixes the first build, not subsequent ones when cargo rebuilds the
        # proc-macro).

        glslangLib = "${pkgs.glslang}/lib";

        linkerWrapper = pkgs.writeShellScript "cc-linker-wrapper" ''
          # Pass all args to the real linker
          ${pkgs.stdenv.cc}/bin/cc "$@"
          STATUS=$?

          # If linking succeeded, check if we just produced a vulkano_shaders .so
          if [ $STATUS -eq 0 ]; then
            for arg in "$@"; do
              case "$arg" in
                *libvulkano_shaders*.so)
                  # Patch: add DT_NEEDED for libglslang.so and bake in RPATH
                  ${pkgs.patchelf}/bin/patchelf \
                    --add-needed libglslang.so \
                    --add-rpath "${glslangLib}" \
                    "$arg" 2>/dev/null || true
                  ;;
              esac
            done
          fi

          exit $STATUS
        '';

      in
      {
        devShells.default = pkgs.mkShell {
          nativeBuildInputs = with pkgs; [
            pkg-config
            shaderc
            cmake
            llvmPackages.libclang
            stdenv.cc.cc
            cargo
            rustc
            patchelf   # needed by the linker wrapper and for the initial patch
            wtype      # zwp_virtual_keyboard_v1 client → injects keys into wayland-20
          ];

          buildInputs = with pkgs; [
            shaderc            # Holds shaderc runtime bin
            shaderc.dev        # Holds the absolute path for headers
            shaderc.static     # Holds libshaderc_combined.a (NOT self-contained; see above)
            glslang            # libglslang.so: provides the unresolved glslang + spv* symbols
            wayland
            vulkan-tools
            vulkan-loader
            vulkan-volk
            vulkan-headers
            dav1d
            openxr-loader
            openssl
            openvr
            pipewire
            dbus
            alsa-lib
            libxkbcommon
            libx11
            libxext
            libxrandr
            libxcb
          ];

          # Set at derivation level (not shellHook) so parallel cargo threads see them.
          SHADERC_LIB_DIR = "${pkgs.shaderc.static}/lib";
          SHADERC_INCLUDE_DIR = "${pkgs.shaderc.dev}/include";
          LIBCLANG_PATH = "${pkgs.llvmPackages.libclang.lib}/lib";
          VULKAN_SDK = "${pkgs.vulkan-headers}";

          # Point cargo's linker for the host target to our wrapper script.
          # The wrapper invokes the real cc linker and then patchelf-fixes any
          # proc-macro .so that has libshaderc_combined's dangling symbols.
          CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER = "${linkerWrapper}";

          shellHook = ''
            export USER="czcollier"
            export USERNAME="czcollier"

            export OPENSSL_DIR="${pkgs.openssl.dev}"
            export OPENSSL_LIB_DIR="${pkgs.openssl.out}/lib"
            export OPENSSL_INCLUDE_DIR="${pkgs.openssl.dev}/include"

            export FORCE_SHADERC_STATIC=1
            export PATH="${pkgs.shaderc}/bin:$PATH"

            # glslang must be in LD_LIBRARY_PATH so rustc can dlopen() the
            # proc-macro .so (which will now have DT_NEEDED: libglslang.so).
            export LD_LIBRARY_PATH="\
${pkgs.glslang}/lib:\
${pkgs.shaderc.static}/lib:\
${pkgs.dav1d}/lib:\
${pkgs.openssl.out}/lib:\
${pkgs.openvr}/lib:\
${pkgs.stdenv.cc.cc.lib}/lib:\
${pkgs.vulkan-loader}/lib:\
${pkgs.libx11}/lib:\
${pkgs.libxcb}/lib:\
${pkgs.libxext}/lib:\
${pkgs.libxrandr}/lib:\
$LD_LIBRARY_PATH"

            # Patch any already-cached vulkano_shaders .so artifacts in-place.
            # This makes the fix effective immediately without needing a full
            # cargo clean; the wrapper script handles future rebuilds.
            for so in \
              target/release/deps/libvulkano_shaders-*.so \
              target/debug/deps/libvulkano_shaders-*.so
            do
              if [ -f "$so" ]; then
                echo "🔧 Patching cached proc-macro: $so"
                ${pkgs.patchelf}/bin/patchelf \
                  --add-needed libglslang.so \
                  --add-rpath "${pkgs.glslang}/lib" \
                  "$so" 2>/dev/null || true
              fi
            done

            echo "✨ WayVR dev shell ready. Linker wrapper + glslang RPATH active."
          '';
        };
      });
}
