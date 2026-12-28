#!/bin/sh
# scripts/build-fast-release.sh OUT [root] -- build OUT/blood and OUT/std-store from a checkout
# the way .github/workflows/compiler-release.yml builds the macOS archive: ThinLTO, a PGO generate
# build, a training workload, llvm-profdata merge, a PGO use build, then the std store.
#
#   BLOOD          seed compiler (default ~/.local/share/blood-fast/blood)
#   BLOOD_RUNNER   optional wrapper called in place of the compiler, given it in B_EXE
#   MODE           pgo (default: LTO + PGO), lto, or plain (no LTO, no PGO)
#   TRAIN_WS       workspace to train on; a copy is checked, tested, dev built and edited.
#                  Unset: `check` of the compiler bootstrap workspace, as the release does.
#   TRAIN_TARGET   dev build target in TRAIN_WS (default app.main)
#   TRAIN_PACKAGE  test package in TRAIN_WS (default engine)
#   TRAIN_FILTERS  test filters, space separated (default "langserve.go/ langserve.py/")
#   TRAIN_EDIT     file in TRAIN_WS given one more line between runs (default engine/api.blood)
#   BLOOD_JOBS     parallel jobs of each build (default 4): the instrumented build has reached a
#                  footprint near 10 GiB
#   MIN_FREE_PCT   on macOS, a build waits until kern.memorystatus_level is above this
#                  (default 50; 0 never waits; after 30 minutes it goes on regardless)
#   WORK_DIR       scratch (default a new directory in /tmp). Sources are compiled from here, so
#                  it must not be under the home directory: paths could reach the outputs.
set -eu
[ $# -ge 1 ] || { echo "usage: $0 OUT [root]" >&2; exit 2; }
die() { echo "build-fast-release.sh: $*" >&2; exit 1; }
mkdir -p "$1"
out=$(cd "$1" && pwd -P)
root=$(cd "${2:-$(dirname "$0")/..}" && pwd -P)
seed=${BLOOD:-$HOME/.local/share/blood-fast/blood}
mode=${MODE:-pgo}
case $mode in pgo|lto|plain) ;; *) die "MODE must be pgo, lto or plain" ;; esac
home=$(cd "$HOME" && pwd -P)
if [ -n "${WORK_DIR:-}" ]; then
    mkdir -p "$WORK_DIR"; work=$(cd "$WORK_DIR" && pwd -P)
else
    work=$(cd "$(mktemp -d /tmp/blood-release.XXXXXX)" && pwd -P)
fi
case $work/ in "$home"/*) die "WORK_DIR must not be under the home directory" ;; esac
[ ! -e "$work/ws" ] || die "WORK_DIR is not empty: $work"

# Our own stores, so that nothing of the caller's is read, reset or pruned.
unset BLOOD_LTO BLOOD_NO_LTO BLOOD_PGO_GENERATE BLOOD_PGO_USE LLVM_PROFILE_FILE
export BLOOD_STD_STORE=0 BLOOD_TELEMETRY=0 BLOOD_CACHE_MAX_GB=80 BLOOD_JOBS="${BLOOD_JOBS:-4}"

run() { # exe args...
    exe=$1; shift
    if [ -n "${BLOOD_RUNNER:-}" ]; then B_EXE=$exe "$BLOOD_RUNNER" "$@"; else "$exe" "$@"; fi
}
sign() { if [ "$(uname -s)" = Darwin ]; then codesign --force --sign - --timestamp=none "$1"; fi; }
profdata_tool() { if [ "$(uname -s)" = Darwin ]; then xcrun llvm-profdata "$@"; else llvm-profdata "$@"; fi; }

boot=$work/ws
sh "$root/tools/stage-bootstrap-ws.sh" "$boot" "$root"

wait_for_memory() {
    [ "$(uname -s)" = Darwin ] || return 0
    min=${MIN_FREE_PCT:-50} waited=0
    while [ "$(sysctl -n kern.memorystatus_level)" -le "$min" ] && [ "$waited" -lt 1800 ]; do
        [ "$waited" -gt 0 ] || echo "waiting for free memory above $min%" >&2
        sleep 15; waited=$((waited + 15))
    done
}

build() { # output, extra environment
    o=$1; shift
    wait_for_memory
    (cd "$boot" && export BLOOD_CACHE_DIR="$work/cache" "$@" && run "$seed" --db "$work/db" build blood.drive.main -o "$o")
}

case $mode in
plain) build "$work/blood" BLOOD_NO_LTO=1 ;;
lto) build "$work/blood" BLOOD_LTO=thin ;;
pgo)
    mkdir -p "$work/profraw"
    build "$work/blood-gen" BLOOD_LTO=thin BLOOD_PGO_GENERATE="$work/profraw"
    sign "$work/blood-gen"
    (
        export BLOOD_CACHE_DIR="$work/train-cache" LLVM_PROFILE_FILE="$work/profraw/blood-%p-%m.profraw"
        if [ -z "${TRAIN_WS:-}" ]; then
            cd "$boot"
            BLOOD_CALLS=off run "$work/blood-gen" check .
            exit
        fi
        # A user workspace takes std from a store beside the compiler or named here. The store has to
        # come from the instrumented compiler itself; building it is part of the training.
        (cd "$boot" && run "$work/blood-gen" build --std-store "$work/gen-store")
        export BLOOD_STD_STORE="$work/gen-store"
        mkdir "$work/train"
        (cd "$TRAIN_WS" && tar --exclude=./.git --exclude=./.blood --exclude=./build -cf - .) | (cd "$work/train" && tar -xf -)
        cd "$work/train"
        target=${TRAIN_TARGET:-app.main} package=${TRAIN_PACKAGE:-engine}
        edit=${TRAIN_EDIT:-engine/api.blood}
        # A failing test still trains: the workload is what counts, not its verdict. A command that
        # does not get through check or build would leave a profile of error paths: that stops.
        train() {
            if run "$work/blood-gen" "$@"; then return 0; else rc=$?; fi
            [ "$1" = test ] && [ "$rc" = 1 ] || die "training: 'blood $*' exited $rc"
        }
        # The fresh store holds no packages yet: the locked dependencies are fetched into it.
        (export BLOOD_STD_STORE=0; run "$seed" pkg fetch)
        train check
        filters=${TRAIN_FILTERS:-langserve.go/ langserve.py/}
        for f in $filters; do train test "$package" -k "$f"; done
        train build "$target" --dev -o "$work/train-bin"
        [ -f "$edit" ] || die "TRAIN_EDIT not found: $edit"
        printf '\nfn pgo_training_probe() -> i64 { 1 }\n' >> "$edit"
        train check
        train test "$package" -k "${filters%% *}"
        train build "$target" --dev -o "$work/train-bin"
    )
    n=$(find "$work/profraw" -name '*.profraw' -size +0c | wc -l | tr -d ' ')
    [ "$n" -ge 1 ] || die "training wrote no profile"
    profdata_tool merge -o "$work/blood.profdata" "$work/profraw"/*.profraw
    profdata_tool show "$work/blood.profdata" | tee "$work/pgo-show.log"
    build "$work/blood" BLOOD_LTO=thin BLOOD_PGO_USE="$work/blood.profdata"
    ;;
esac

if nm "$work/blood" | grep -q '__llvm_profile_'; then die "blood carries profile instrumentation"; fi
rm -rf "$out/blood" "$out/std-store"
cp "$work/blood" "$out/blood"
if [ "$(uname -s)" = Darwin ]; then strip -x "$out/blood"; fi
sign "$out/blood"
(cd "$boot" && export BLOOD_CACHE_DIR="$work/store-cache" && run "$out/blood" build --std-store "$out/std-store")
[ -s "$out/std-store/sysroot.k2" ] || die "no std store"
chmod -R u+rwX,go+rX,go-w "$out/std-store"

# The outputs are published: the builder's home directory must not be in them. Other paths of that
# shape may be text from the sources; they are shown to be looked at.
if LC_ALL=C grep -raqF -e "$home/" "$out/blood" "$out/std-store"; then
    die "the home directory path is embedded in the outputs"
fi
LC_ALL=C grep -raohE '(/Users|/home)/[A-Za-z0-9._/-]{0,60}' "$out/blood" "$out/std-store" | sort -u | head >&2 || :
echo "built $mode: $out/blood $out/std-store (scratch: $work)"
