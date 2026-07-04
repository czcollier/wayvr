{
  description = "Persistent High-Performance WayVR Development Shell";

  inputs = {
    nixpkgs.url  = "github:nixos/nixpkgs/nixos-unstable";
    utils.url    = "github:numtide/flake-utils";
    main-env.url = "path:/home/czcollier/.config/home-manager";
  };

  outputs = { self, nixpkgs, utils, main-env, ... }:
    utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs { inherit system; };

        # -----------------------------------------------------------------------
        # vulkano_shaders proc-macro fix
        # (see earlier comments for full explanation)
        # -----------------------------------------------------------------------
        # pkgs.glslang is a multi-output derivation; outputs are [ "bin" "out" "dev" ].
        # The default output ("bin") has NO lib/ directory — only glslc/glslangValidator.
        # We must use pkgs.glslang.out to get the output that contains libglslang.so.
        glslangLib = "${pkgs.glslang.out}/lib";

        linkerWrapper = pkgs.writeShellScript "cc-linker-wrapper" ''
          ${pkgs.stdenv.cc}/bin/cc "$@"
          STATUS=$?
          if [ $STATUS -eq 0 ]; then
            for arg in "$@"; do
              case "$arg" in
                *libvulkano_shaders*.so)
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

        # -----------------------------------------------------------------------
        # cmake 4.0 compatibility wrapper
        #
        # cmake 4.0 (nixpkgs unstable, mid-2025) removed backward compatibility
        # with cmake_minimum_required(VERSION < 3.5).  The shaderc-sys 0.8.3
        # vendored source has an old CMakeLists.txt that triggers this error when
        # shaderc-sys falls back to building from source.
        #
        # KEY: writeShellScriptBin creates a package with bin/cmake so the name
        # matches what cargo build scripts invoke.  Adding it BEFORE cmake in
        # nativeBuildInputs means PATH resolution hits this wrapper first.
        # -----------------------------------------------------------------------
        cmakeWrapper = pkgs.writeShellScriptBin "cmake" ''
          exec ${pkgs.cmake}/bin/cmake -DCMAKE_POLICY_VERSION_MINIMUM=3.5 "$@"
        '';

      in
      {
        devShells.default = pkgs.mkShell {

          nativeBuildInputs = with pkgs; [
            cmakeWrapper    # MUST come before cmake — provides bin/cmake that wraps it
            pkg-config
            cmake
            ninja           # shaderc-sys cmake fallback uses Ninja generator
            llvmPackages.libclang
            stdenv.cc.cc
            cargo
            rustc
            patchelf
            wtype
          ];

          buildInputs = with pkgs; [
            shaderc            # runtime binary (glslc etc.)
            shaderc.dev        # headers
            shaderc.static     # libshaderc_combined.a
            glslang            # libglslang.so — needed by vulkano_shaders proc-macro
            glslang.out        # the lib output (outputs: bin/out/dev) — has libglslang.so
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

          # Set at derivation level so parallel cargo threads see them.
          SHADERC_LIB_DIR     = "${pkgs.shaderc.static}/lib";
          SHADERC_INCLUDE_DIR = "${pkgs.shaderc.dev}/include";
          LIBCLANG_PATH       = "${pkgs.llvmPackages.libclang.lib}/lib";

          # Do NOT set VULKAN_SDK to vulkan-headers.
          # shaderc-sys checks $VULKAN_SDK/lib/ for shaderc libraries; vulkan-headers
          # has no lib/ directory, so shaderc-sys concludes "not found" and falls back
          # to a cmake source build — even though SHADERC_LIB_DIR is correctly set.
          # vulkano finds Vulkan via pkg-config (vulkan-headers provides vulkan.pc),
          # so VULKAN_SDK is not needed.

          CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER = "${linkerWrapper}";

          shellHook = ''
            export USER="czcollier"
            export USERNAME="czcollier"

            export OPENSSL_DIR="${pkgs.openssl.dev}"
            export OPENSSL_LIB_DIR="${pkgs.openssl.out}/lib"
            export OPENSSL_INCLUDE_DIR="${pkgs.openssl.dev}/include"

            export SHADERC_LIB_DIR="${pkgs.shaderc.static}/lib"
            export SHADERC_INCLUDE_DIR="${pkgs.shaderc.dev}/include"
            export LIBCLANG_PATH="${pkgs.llvmPackages.libclang.lib}/lib"
            export FORCE_SHADERC_STATIC=1

            # cmakeWrapper (bin/cmake) is in nativeBuildInputs ahead of the real cmake,
            # so PATH is already correct — no manual PATH manipulation needed.

            # Prevent shaderc-sys from probing VULKAN_SDK/lib/ (vulkan-headers has no
            # lib/ directory, which makes shaderc-sys fall back to a cmake source build
            # even when SHADERC_LIB_DIR is correctly set).
            unset VULKAN_SDK

            export LD_LIBRARY_PATH="\
${pkgs.glslang.out}/lib:\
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
''${LD_LIBRARY_PATH:-}"

            # Patch any already-cached vulkano_shaders .so artifacts in-place.
            for so in \
              target/release/deps/libvulkano_shaders-*.so \
              target/debug/deps/libvulkano_shaders-*.so
            do
              if [ -f "$so" ]; then
                echo "🔧 Patching cached proc-macro: $so"
                ${pkgs.patchelf}/bin/patchelf \
                  --add-needed libglslang.so \
                  --add-rpath "${pkgs.glslang.out}/lib" \
                  "$so" 2>/dev/null || true
              fi
            done

            echo "✨ WayVR dev shell ready."
            echo "   cmake wrapper → ${cmakeWrapper}/bin/cmake (CMAKE_POLICY_VERSION_MINIMUM=3.5)"
            echo "   SHADERC_LIB_DIR → ${pkgs.shaderc.static}/lib"
            echo "   glslang.out     → ${pkgs.glslang.out}/lib"
          '';
        };
      });
}
