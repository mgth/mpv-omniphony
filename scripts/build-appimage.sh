#!/usr/bin/env bash
# Package a built mpv (with ad_orender) and its fallback liborender into a
# portable Linux AppImage.
#
# The plain Linux zip links the build host's own sonames (Ubuntu 24.04:
# liblua5.2.so.0, libass.so.9, …) next to the few libraries it bundles, and
# runs nowhere else — on Fedora or Arch it stops at "error while loading shared
# libraries" (mgth/Omniphony#605). The AppImage carries the whole library
# closure with it, so the host only needs glibc >= the build host's and its
# desktop stack. mpv's libraries are resolved like the loader does: when some
# come from a dependency prefix, put it on LD_LIBRARY_PATH. That makes the build host the oldest distribution the AppImage runs
# on: build it on the oldest one to support (Ubuntu 24.04 in CI), and see
# GLIBC_MAX below.
#
# Usage: scripts/build-appimage.sh <mpv-build-dir> <liborender.so.N> <out.AppImage> [<omniphony-tracker>]
#   <mpv-build-dir>  the meson build dir holding the `mpv` binary (…/_b); the
#                    desktop file and icon come from its source tree (..)
#   <liborender.so.N> fallback engine, named after its own soname
#   <omniphony-tracker> optional: the head-tracker helper (a file of that
#                    name) the engine starts for hardware head trackers
#                    (Omniphony's omniphony-tracker/). Installed in usr/bin beside
#                    mpv, where the engine looks for it, with its libraries
#                    deployed like mpv's. Omitted: the image has no helper.
#
# Env: TOOLS_DIR  where the pinned linuxdeploy/appimagetool are cached
#                 (default: build/appimage-tools)
#      GLIBC_MAX  newest glibc symbol version anything in the image may need
#                 (default: 2.38, the documented floor)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[ $# -eq 3 ] || [ $# -eq 4 ] || { sed -n '2,/^set -e/p' "$0" | sed 's/^# \{0,1\}//;$d' >&2; exit 2; }
BUILD_DIR="$(cd "$1" && pwd)"
LIBORENDER="$2"
OUT="$(realpath -m "$3")"
TRACKER="${4:-}"
MPV_SRC="$(cd "$BUILD_DIR/.." && pwd)"
TOOLS_DIR="${TOOLS_DIR:-$REPO_ROOT/build/appimage-tools}"

[ -x "$BUILD_DIR/mpv" ] || { echo "!! no mpv binary in $BUILD_DIR" >&2; exit 1; }
[ -f "$LIBORENDER" ] || { echo "!! no liborender at $LIBORENDER" >&2; exit 1; }
if [ -n "$TRACKER" ]; then
    [ -x "$TRACKER" ] || { echo "!! no executable head-tracker helper at $TRACKER" >&2; exit 1; }
    # The engine looks for this exact name; linuxdeploy keeps the file's own.
    [ "$(basename "$TRACKER")" = omniphony-tracker ] \
        || { echo "!! the head-tracker helper must be named omniphony-tracker: $TRACKER" >&2; exit 1; }
fi

# Pinned tools. appimagetool >= 1.9 embeds the static type2 runtime, so the
# resulting AppImage mounts through fusermount3 and does not need libfuse2 on
# the host (Fedora and recent Ubuntu no longer install it).
LINUXDEPLOY_URL=https://github.com/linuxdeploy/linuxdeploy/releases/download/1-alpha-20251107-1/linuxdeploy-x86_64.AppImage
LINUXDEPLOY_SHA256=c20cd71e3a4e3b80c3483cef793cda3f4e990aca14014d23c544ca3ce1270b4d
APPIMAGETOOL_URL=https://github.com/AppImage/appimagetool/releases/download/1.9.1/appimagetool-x86_64.AppImage
APPIMAGETOOL_SHA256=ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0
# appimagetool otherwise downloads the runtime from the `continuous` tag.
RUNTIME_URL=https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-x86_64
RUNTIME_SHA256=2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d

fetch_tool() { # <url> <sha256> -> path
    local dest="$TOOLS_DIR/$(basename "$1")"
    if [ ! -f "$dest" ] || ! echo "$2  $dest" | sha256sum -c --status; then
        curl -fsSL --retry 3 -o "$dest.part" "$1"
        echo "$2  $dest.part" | sha256sum -c --quiet
        mv "$dest.part" "$dest"
    fi
    chmod +x "$dest"
    echo "$dest"
}
mkdir -p "$TOOLS_DIR"
LINUXDEPLOY=$(fetch_tool "$LINUXDEPLOY_URL" "$LINUXDEPLOY_SHA256")
APPIMAGETOOL=$(fetch_tool "$APPIMAGETOOL_URL" "$APPIMAGETOOL_SHA256")
RUNTIME=$(fetch_tool "$RUNTIME_URL" "$RUNTIME_SHA256")
# CI runners and containers have no FUSE: run the tools from their own
# extracted payload instead of mounting them.
export APPIMAGE_EXTRACT_AND_RUN=1

APPDIR="$(mktemp -d)/mpv-omniphony.AppDir"
trap 'rm -rf "$(dirname "$APPDIR")"' EXIT
mkdir -p "$APPDIR/usr/bin"

# Desktop entry: mpv's own, renamed so an AppImage integrator (Gear Lever,
# AppImageLauncher) does not collide with a distro mpv. Exec stays `mpv`, the
# binary inside the AppDir.
sed -e 's/^Name=.*/Name=mpv-omniphony/' \
    -e 's/^Icon=.*/Icon=mpv-omniphony/' \
    -e '/^Name\[/d' \
    "$MPV_SRC/etc/mpv.desktop" > "$(dirname "$APPDIR")/mpv-omniphony.desktop"
cp "$MPV_SRC/etc/mpv.svg" "$(dirname "$APPDIR")/mpv-omniphony.svg"

# Libraries that must come from the host, on top of linuxdeploy's own
# excludelist (glibc, libGL/EGL, libdrm, X11, fontconfig, …):
#  - libstdc++/libgcc_s: the host's GPU driver (Mesa's LLVM, NVIDIA) is loaded
#    into this process and needs the host's, newer C++ runtime.
#  - libvulkan: the loader must match the host's ICDs.
#  - libva*: libva finds its drivers under a compile-time path
#    (/usr/lib/x86_64-linux-gnu/dri on the build host, /usr/lib64/dri on
#    Fedora) and refuses drivers built for a newer VA-API minor, so a bundled
#    copy would silently disable VA-API decoding.
#  - libpipewire: its client modules are looked up under a compile-time path
#    too, and must speak the host daemon's protocol version.
#  - libasound: its plugins (pipewire, pulse) and config live on the host.
# Not libwayland-*, which used to be here: mpv needs Wayland >= 1.23 and the
# oldest host the image runs on (Ubuntu 24.04) has 1.22, so the image carries
# the copy mpv was built against. It is then the only one in the process: the
# host's EGL/Vulkan WSI gets it under the same soname, which works as long as
# it is at least as new as the host's (Wayland only ever adds symbols; see the
# WAYLAND pin in .github/actions/deps-linux/action.yml).
EXCLUDES=(
    'libstdc++.so*' 'libgcc_s.so*'
    'libvulkan.so*'
    'libva.so*' 'libva-drm.so*' 'libva-x11.so*' 'libva-wayland.so*'
    'libpipewire-0.3.so*'
    'libasound.so*'
)
exclude_args=()
for e in "${EXCLUDES[@]}"; do exclude_args+=(--exclude-library "$e"); done

# The reverse: on linuxdeploy's excludelist, and carried all the same.
#  - libfribidi: not on every desktop (a Plasma install without GTK apps has
#    none), and self-contained — no plugins, no data paths.
#  - libwayland-client: see above. linuxdeploy excludes it and not
#    libwayland-cursor/-egl, which without this would be bundled next to the
#    host's older libwayland-client.
# Each is taken from where mpv's loader finds it (a dependency prefix on
# LD_LIBRARY_PATH included), and must be one of mpv's libraries.
FORCE=(libfribidi.so.0 libwayland-client.so.0)
mpv_libs=$(ldd "$BUILD_DIR/mpv")
force_args=()
for l in "${FORCE[@]}"; do
    path=$(awk -v l="$l" '$1 == l && $2 == "=>" {print $3; exit}' <<<"$mpv_libs")
    [ -f "$path" ] || { echo "!! mpv does not load $l on the build host" >&2; exit 1; }
    force_args+=(--library "$path")
done

# The head-tracker helper is a second executable, deployed like mpv: into
# usr/bin, its libraries into usr/lib behind the same excludelist. Besides
# glibc it links libdbus-1 (BlueZ, for the Bluetooth tracker), which is not
# on linuxdeploy's excludelist: it is bundled with its dependencies, like the
# copy mpv's PulseAudio client already brings. That is safe: the D-Bus wire
# protocol is stable, and the helper runs as a process of its own, so its
# copy never meets a host library loaded into the same process.
tracker_args=()
[ -z "$TRACKER" ] || tracker_args+=(--executable "$TRACKER")

"$LINUXDEPLOY" --appdir "$APPDIR" \
    --executable "$BUILD_DIR/mpv" \
    "${tracker_args[@]}" \
    "${force_args[@]}" \
    --desktop-file "$(dirname "$APPDIR")/mpv-omniphony.desktop" \
    --icon-file "$(dirname "$APPDIR")/mpv-omniphony.svg" \
    "${exclude_args[@]}"

# liborender is dlopen'd, not linked, so linuxdeploy does not see it. mpv's
# loader looks next to /proc/self/exe — usr/bin inside the mounted image —
# after $ORENDER_LIBRARY and the Studio-deployed engine, same as the zip.
cp "$LIBORENDER" "$APPDIR/usr/bin/$(basename "$LIBORENDER")"
for l in "${FORCE[@]}"; do
    [ -f "$APPDIR/usr/lib/$l" ] \
        || { echo "!! linuxdeploy did not bundle $l" >&2; exit 1; }
done
if [ -n "$TRACKER" ]; then
    [ -x "$APPDIR/usr/bin/omniphony-tracker" ] \
        || { echo "!! linuxdeploy did not install omniphony-tracker in usr/bin" >&2; exit 1; }
fi

# Nothing in the bundle may still point at a library that is neither bundled,
# excluded on purpose, nor part of the base system linuxdeploy trusts.
unresolved=$(find "$APPDIR/usr" -type f \( -name mpv -o -name omniphony-tracker -o -name '*.so*' \) -print0 \
    | xargs -0 ldd 2>/dev/null | awk '/not found/ {print $1}' | sort -u || true)
if [ -n "$unresolved" ]; then
    echo "!! libraries not found on the build host:" >&2
    echo "$unresolved" >&2
    exit 1
fi

# glibc is the one library the image always takes from the host, so the
# newest GLIBC_x.y symbol version needed by anything inside is the oldest
# distribution it starts on. A build host newer than intended raises it
# without any other sign: the image still passes on that host and on current
# Fedora, and fails on the Ubuntu LTS with "version `GLIBC_2.43' not found".
# A file that cannot be inspected fails the build: taken as "needs no glibc
# symbol", a missing or failing objdump would let any image through.
GLIBC_MAX="${GLIBC_MAX:-2.38}"
too_new=$(find "$APPDIR/usr" -type f \( -name mpv -o -name omniphony-tracker -o -name '*.so*' \) | sort \
    | while read -r f; do
        # A file whose header cannot be read is not "not an ELF": an
        # unreadable library would skip the check below (pipefail carries
        # head's status).
        if ! magic=$(head -c 4 "$f" | od -An -tx1 | tr -d ' \n'); then
            echo "!! could not read ${f#"$APPDIR/"}" >&2
            exit 1
        fi
        # Not an ELF file (a linker script, a text file named *.so*): nothing
        # to check.
        [ "$magic" = 7f454c46 ] || continue
        if ! refs=$(LC_ALL=C objdump -p "$f" 2>&1); then
            echo "!! objdump could not read ${f#"$APPDIR/"}:" >&2
            echo "$refs" >&2
            exit 1
        fi
        # The version references of the file, one per line as
        # "<hash> <flags> <index> <name>". A reference flagged weak
        # (VER_FLG_WEAK, 0x2) does not count: the linker sets it when every
        # symbol bound to that version is a weak one, and the loader then
        # starts the file on a glibc without the version, the symbols
        # resolving to null. That is how Rust's standard library reaches
        # pidfd_spawnp and pidfd_getpid (GLIBC_2.39) once the engine starts
        # a process: it tests the address and falls back to fork/exec. Read
        # from the symbol table instead (objdump -T), the weak import looks
        # like a requirement and fails an image that starts on the floor.
        # No GLIBC reference at all is a pass.
        parsed=0 v=
        while read -r _ flags _ name; do
            [[ "$name" =~ ^GLIBC_[0-9][0-9.]*$ && "$flags" =~ ^0x[0-9a-f]+$ ]] || continue
            parsed=1
            (( flags & 2 )) && continue
            v=$(printf '%s\n' "$v" "${name#GLIBC_}" | sort -V | tail -n1)
        done <<<"$refs"
        # GLIBC versions in the dump and none understood above: objdump
        # prints them in another form, and reading that as "needs no glibc
        # symbol" would let any image through.
        if [ "$parsed" -eq 0 ] && grep -q 'GLIBC_[0-9]' <<<"$refs"; then
            echo "!! could not read the glibc version references of ${f#"$APPDIR/"}" >&2
            exit 1
        fi
        [ -n "$v" ] || continue
        if [ "$(printf '%s\n' "$v" "$GLIBC_MAX" | sort -V | tail -n1)" != "$GLIBC_MAX" ]; then
            echo "  GLIBC_$v  ${f#"$APPDIR/"}"
        fi
    done)
if [ -n "$too_new" ]; then
    echo "!! these need a glibc newer than $GLIBC_MAX (build host too recent?):" >&2
    echo "$too_new" >&2
    exit 1
fi

ARCH=x86_64 "$APPIMAGETOOL" --no-appstream --runtime-file "$RUNTIME" "$APPDIR" "$OUT"
echo ">> $OUT ($(du -h "$OUT" | cut -f1))"
