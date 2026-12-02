#!/usr/bin/env bash
# RecompLauncher's program on Linux (recomplauncher.json; DEVLOG "RecompLauncher on Linux"): the
# counterpart of the Windows setup exe's windowless modes (launcher/FalenaSetup/Cli.cs). Released
# as FalenaReborn.sh at the top of FalenaReborn-<tag>-Linux-x64.tar.gz, beside recomplauncher.json.
#
#   FalenaReborn.sh --prepare --iso=FILE [--jp-iso=FILE] [--hd-pack]
#       builds the game with setup.sh and prints "progress F text" lines; exit 0 when built.
#   FalenaReborn.sh --play --iso=FILE
#       starts the built game with that disc image; its output goes to logs/play-DATE.log.
#
# --build-tools (a Windows-only option of the same manifest) is accepted and ignored: on Linux the
# build tools are system packages, which need sudo; a missing one stops --prepare with the list.
#
# Under the launcher (RECOMPLAUNCHER_DATA set) everything goes into that folder: the build in
# {data}/game, settings.ini, textures/ and voices/ in {data} (SUIKODEN_DATA_DIR for the game).
# Without it: the project copy this script is in, or else ~/.local/share/Falena-Reborn/game.
#
# Exit codes: 0 done; 1 the build failed (reason on the last line); 2 not built (--play) or no
# disc image (--prepare); 3 disc image not found (--play); 4 system packages missing; 5 running in
# the RecompLauncher Flatpak, which can't build or run the game.
#
# Test overrides: FALENA_SETUP_INSTALL_DIR (the build folder), FALENA_SETUP_SOURCE_URL (the
# project's source archive: an http(s) URL or a local .tar.gz).
set -uo pipefail

# The project ref the release was made from; CI stamps the tag (.github/workflows/setup-exe.yml).
source_ref="main"
repo="https://github.com/Fructose0517/falena-reborn"

mode="" iso="" jp_iso="" hd_pack=0
for arg in "$@"; do
    case "$arg" in
        --prepare) mode=prepare ;;
        --play) mode=play ;;
        --iso=*) iso="${arg#--iso=}" ;;
        --jp-iso=*) jp_iso="${arg#--jp-iso=}" ;;
        --hd-pack) hd_pack=1 ;;
        --build-tools) ;; # (Windows only)
        -h|--help) sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) ;; # (a launch option the player added: not ours)
    esac
done
if [[ -z "$mode" ]]; then
    echo "Give --prepare or --play (see $0 --help). To build by hand, use setup.sh." >&2
    exit 1
fi

# The RecompLauncher Flatpak's sandbox has no compiler, CMake or FFmpeg headers and can't start
# programs installed on the PC (RecompLauncher's docs/FLATPAK.md), so the game can't be built there.
if [[ -n "${FLATPAK_ID:-}" || -f /.flatpak-info ]]; then
    echo "Falena Reborn is built on your PC from your disc, which the Flatpak version of RecompLauncher can't do (its sandbox has no compiler)."
    echo "Use the AppImage or .deb version of RecompLauncher, or build it yourself with setup.sh: $repo#on-linux"
    exit 5
fi

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
data="${RECOMPLAUNCHER_DATA:-}"
if [[ -n "$data" ]]; then
    mkdir -p "$data" && data="$(cd "$data" && pwd)"
    export FALENA_SETUP_DATA_DIR="${FALENA_SETUP_DATA_DIR:-$data}"
    export SUIKODEN_DATA_DIR="${SUIKODEN_DATA_DIR:-$data}"
    root="${FALENA_SETUP_INSTALL_DIR:-$data/game}"
elif [[ -n "${FALENA_SETUP_INSTALL_DIR:-}" ]]; then
    root="$FALENA_SETUP_INSTALL_DIR"
elif [[ -f "$here/setup.sh" ]]; then
    root="$here"            # (beside setup.sh: a project copy)
elif [[ -f "$here/../setup.sh" ]]; then
    root="$(dirname "$here")" # (tools/ of a project copy)
else
    root="${XDG_DATA_HOME:-$HOME/.local/share}/Falena-Reborn/game"
fi
mkdir -p "$root" && root="$(cd "$root" && pwd)"
logs="$root/logs"
exe="$root/build/linux-runtime/ps2xRuntime/FalenaReborn"
elf="$root/private/game/SLUS_212.91"
built() { [[ -x "$exe" && -f "$elf" ]]; }

last_progress=""
say() { # (the compiles print thousands of "[n/total]" lines: repeats are dropped)
    if [[ "$1" == progress\ * ]]; then
        [[ "$1" == "$last_progress" ]] && return
        last_progress="$1"
    fi
    printf '%s\n' "$1"
}

# --- --play ----------------------------------------------------------------------------------------
if [[ "$mode" == play ]]; then
    built || exit 2
    [[ -n "$iso" && -f "$iso" ]] || exit 3
    mkdir -p "$logs"
    # The 10 newest runs are kept (this one included), as play.sh does.
    ls -1 "$logs"/play-*.log 2>/dev/null | sort -r | tail -n +10 | while read -r old; do rm -f "$old"; done
    # As play.sh: the runtime reads the disc through the image and the disc's own CD service.
    export SUIKODEN_DISC_IMAGE="$(realpath -- "$iso")"
    export SUIKODEN_EXPERIMENTAL_CDVD=1
    cd "$(dirname "$exe")" || exit 1
    exec "$exe" "$elf" > "$logs/play-$(date +%Y-%m-%d_%H-%M-%S).log" 2>&1
fi

# --- --prepare -------------------------------------------------------------------------------------
if [[ -z "$iso" || ! -f "$iso" ]]; then
    say "The disc image was not found: ${iso:-(none given)}"
    exit 2
fi
iso="$(realpath -- "$iso")"
jobs=$(( $(nproc 2>/dev/null || echo 4) - 2 )); (( jobs >= 1 )) || jobs=1
setup_args=(--iso "$iso" --jobs "$jobs")
((hd_pack)) && setup_args+=(--hd-pack default)
if [[ -n "$jp_iso" && -f "$jp_iso" ]]; then # (an empty --jp-iso= is the skipped optional disc)
    jp_iso="$(realpath -- "$jp_iso")"
    setup_args+=(--japanese-iso "$jp_iso")
else
    jp_iso=""
fi

# The project's files: GitHub's source archive of the ref this script was released with (only the
# project's own files, no game code or data). A project copy (no .source-ref) is never overwritten.
url="${FALENA_SETUP_SOURCE_URL:-$repo/archive/$source_ref.tar.gz}"
source_marker="$root/.source-ref"
source_up_to_date() {
    [[ -f "$root/setup.sh" ]] || return 1
    [[ ! -f "$source_marker" ]] || [[ "$(< "$source_marker")" == "$url" ]]
}
fetch_source() {
    local archive="$root/.source-download.tar.gz"
    if [[ -f "$url" ]]; then
        cp -f -- "$url" "$archive" || return 1
    elif command -v curl >/dev/null; then
        curl -fsSL --retry 3 -o "$archive" "$url" || return 1
    elif command -v wget >/dev/null; then
        wget -q -O "$archive" "$url" || return 1
    else
        python3 -c 'import sys, urllib.request; urllib.request.urlretrieve(sys.argv[1], sys.argv[2])' "$url" "$archive" || return 1
    fi
    # GitHub archives put everything under one "<repo>-<ref>/" folder: it is dropped. Files of the
    # player's build (private/, build/, external/, .venv/, .setup.json) aren't in it, so they stay.
    tar -xzf "$archive" -C "$root" --strip-components=1 --no-same-owner || return 1
    rm -f "$archive"
    [[ -f "$root/setup.sh" ]] || { echo "The downloaded archive has no setup.sh."; return 1; }
    chmod +x "$root/setup.sh" "$root/play.sh" "$root/tools/build-linux.sh" 2>/dev/null
    printf '%s\n' "$url" > "$source_marker"
}

# What a finished build was made from; written last, removed before a build starts.
marker="$root/.prepared"
made="linux $source_ref|$iso|hd-pack=$hd_pack|jp-iso=$jp_iso"
if built && source_up_to_date && [[ -f "$marker" && "$(< "$marker")" == "$made" ]]; then
    say "progress 1 Already built"
    exit 0
fi
rm -f "$marker"
if ! source_up_to_date; then
    say "progress 0 Downloading the project's files"
    if ! out="$(fetch_source 2>&1)"; then
        [[ -n "$out" ]] && printf '%s\n' "$out"
        say "The project's files could not be downloaded from $url."
        exit 1
    fi
fi

# System packages need sudo, which a launcher can't give: stop early with the list setup.sh prints.
if ! check="$(bash "$root/setup.sh" --check-only 2>&1)"; then
    printf '%s\n' "$check" | sed 's/\x1b\[[0-9;]*m//g' | grep -v -e '^\s*$' -e '^\[[0-9:]*\] '
    say "Some packages the build needs are missing. Install them with the command above (it needs your password), then press Set Up Again."
    exit 4
fi

# setup.sh's step lines ("[mm:ss] text", in cyan) as parts of the progress bar: (start, text).
step_of() {
    case "$1" in
        "Checking the build tools") echo "0.00 Checking the build tools" ;;
        "Preparing a Python environment"*) echo "0.01 Preparing the build scripts" ;;
        "Fetching the recompiler"*) echo "0.02 Fetching the recompiler and the GPU renderer" ;;
        "Building the recompiler") echo "0.06 Building the recompiler" ;;
        "Checking and extracting your disc") echo "0.20 Checking and reading your disc" ;;
        "Importing your PCSX2 saves") echo "0.23 Checking and reading your disc" ;;
        "Unpacking the game's code overlays") echo "0.23 Checking and reading your disc" ;;
        "Recompiling the game's code") echo "0.24 Recompiling the game's code" ;;
        "Recompiling overlay "*) echo "0.28 Recompiling the game's code" ;;
        "Extracting the disc's CD driver") echo "0.31 Recompiling the game's code" ;;
        "Installing the HD texture pack") echo "0.32 Installing the HD texture pack" ;;
        "Building the Japanese voices") echo "0.38 Building the Japanese voices" ;;
        "Building the game"*) echo "0.42 Compiling the game (about 15 minutes)" ;;
    esac # ("Done.": "progress 1 Built" comes once .prepared is written)
}
# Where each step's "[n/total]" lines end (hundredths): the start of the next step after it.
next_start() {
    case "$1" in
        0.00) echo 1 ;; 0.01) echo 2 ;; 0.02) echo 6 ;; 0.06) echo 20 ;; 0.20|0.23) echo 24 ;;
        0.24) echo 28 ;; 0.28) echo 31 ;; 0.31) echo 32 ;; 0.32) echo 38 ;; 0.38) echo 42 ;;
        *) echo 100 ;;
    esac
}

mkdir -p "$logs"
log="$logs/setup-$(date +%Y-%m-%d_%H-%M-%S).log"
echo "Falena Reborn setup (RecompLauncher, Linux): ${setup_args[*]}" > "$log"
failure="" start="0.00" end=1 text="Checking the build tools" code=1
esc=$'\x1b'
while IFS= read -r raw; do
    if [[ "$raw" == "@@EXIT "* ]]; then # (the last line: setup.sh's exit code)
        code="${raw#@@EXIT }"
        continue
    fi
    printf '%s\n' "$raw" >> "$log"
    line="${raw//$'\r'/}"
    if [[ "$line" == "$esc[36m["*"] "* ]]; then # a step
        line="${line#*] }"; line="${line%"$esc[0m"}"
        if s="$(step_of "$line")" && [[ -n "$s" ]]; then
            start="${s%% *}" text="${s#* }" end="$(next_start "${s%% *}")"
            say "progress $start $text"
        fi
        continue
    fi
    if [[ "$line" == "$esc[31m"* ]]; then # setup.sh's fail(): the reason
        failure="${line#"$esc[31m"}"; failure="${failure%"$esc[0m"}"
        failure="${failure/run .\/setup.sh again/press Set Up Again}" # (setup.sh's words for a terminal)
        continue
    fi
    [[ "$line" == *"$esc"* ]] && line="$(printf '%s' "$line" | sed 's/\x1b\[[0-9;]*m//g')"
    # "[n/total]" lines of the compiles move the bar inside their step (in thousandths).
    if [[ "$line" =~ ^\[([0-9]+)/([0-9]+)\] ]] && (( BASH_REMATCH[2] > 0 )); then
        s=$(( 10#${start/./} * 10 )) e=$(( end * 10 ))
        f=$(( s + (e - s) * BASH_REMATCH[1] / BASH_REMATCH[2] ))
        if (( f >= 1000 )); then f=999; fi
        say "$(printf 'progress 0.%03d %s' "$f" "$text")"
    fi
    say "$line"
done < <(cd "$root" && bash ./setup.sh "${setup_args[@]}" 2>&1; echo "@@EXIT $?")
[[ "$code" =~ ^[0-9]+$ ]] || code=1
echo "exit code $code" >> "$log"
if (( code != 0 )) || ! built; then
    # (the player reads the last lines first: the reason goes last)
    say "${failure:-The build stopped with code $code.} The full log is in $log."
    (( code != 0 )) && exit "$code"
    exit 1
fi
printf '%s' "$made" > "$marker"
say "progress 1 Built"
exit 0
