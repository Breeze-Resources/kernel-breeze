#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    printf 'Usage: [BOOT_IMG=/path/to/boot.img] [CLANG_DIR=/path/to/clang] [OUT_DIR=out/breeze] [JOBS=N] ./build-breeze.sh\n'
    exit 0
fi
if (( $# )); then
    printf 'Unknown argument: %s\n' "$1" >&2
    exit 2
fi

kernel_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
out_dir=${OUT_DIR:-"$kernel_dir/out/breeze"}
mkdir -p -- "$out_dir"
out_dir=$(cd -- "$out_dir" && pwd)
cache="$out_dir/downloads"
mkdir -p -- "$cache"
scratch=$(mktemp -d "$cache/.build.XXXXXX")
trap 'rm -rf -- "$scratch"' EXIT

git -C "$kernel_dir" submodule update --init -- KernelSU

aosp=https://android.googlesource.com/platform
android_tag=android-16.0.0_r1
toolchain=${CLANG_DIR:-"$cache/clang-r416183b"}
boot_url='https://cdn.noescape.me/0:/Astronauts/Xen/Breeze/BootImage/boot.img'
download() {
    curl -fsSL --retry 3 "$1" -o "$2"
}

if [[ -z ${CLANG_DIR:-} && ! -x "$toolchain/bin/clang" ]]; then
    clang_url="$aosp/prebuilts/clang/host/linux-x86/+archive/refs/heads/android12-release/clang-r416183b.tar.gz"
    for attempt in 1 2 3; do
        printf 'Fetching Android Clang r416183b (%s/3)\n' "$attempt"
        mkdir "$scratch/clang"
        if download "$clang_url" "$scratch/clang.tar.gz" &&
           tar -xzf "$scratch/clang.tar.gz" -C "$scratch/clang" &&
           [[ -x "$scratch/clang/bin/clang" ]]; then
            break
        fi
        rm -rf -- "$scratch/clang"
    done
    if [[ ! -x "$scratch/clang/bin/clang" ]]; then
        printf 'Could not download a complete Clang archive. Set CLANG_DIR to use an existing installation.\n' >&2
        exit 1
    fi
    mv -T -- "$scratch/clang" "$toolchain"
fi
if [[ ! -x "$toolchain/bin/clang" ]]; then
    printf 'Clang executable missing from %s/bin\n' "$toolchain" >&2
    exit 1
fi
toolchain=$(cd -- "$toolchain" && pwd)
export PATH="$toolchain/bin:$PATH"

boot_img=${BOOT_IMG:-"$cache/boot.img"}
if [[ -z ${BOOT_IMG:-} && ! -f "$boot_img" ]]; then
    download "$boot_url" "$scratch/source.img"
    printf '%s  %s\n' af4f81740a24d7ff1c92de5594736420dcd0c7d07238cb7c0438b326676b18c4 "$scratch/source.img" | sha256sum --check
    mv -- "$scratch/source.img" "$boot_img"
fi
test -s "$boot_img"

boot_tools="$cache/mkbootimg-$android_tag"
if [[ ! -d "$boot_tools" ]]; then
    download "$aosp/system/tools/mkbootimg/+archive/refs/tags/$android_tag.tar.gz" "$scratch/mkbootimg.tar.gz"
    mkdir "$scratch/mkbootimg"
    tar -xzf "$scratch/mkbootimg.tar.gz" -C "$scratch/mkbootimg"
    mv -T -- "$scratch/mkbootimg" "$boot_tools"
fi
avbtool="$cache/avbtool-$android_tag.py"
if [[ ! -f "$avbtool" ]]; then
    download "$aosp/external/avb/+/refs/tags/$android_tag/avbtool.py?format=TEXT" "$scratch/avbtool.b64"
    base64 -d "$scratch/avbtool.b64" > "$scratch/avbtool.py"
    mv -- "$scratch/avbtool.py" "$avbtool"
fi

python3 "$avbtool" info_image --image "$boot_img" > "$scratch/avb-info"
if ! grep -Eq '^Algorithm:[[:space:]]+NONE$' "$scratch/avb-info" ||
   ! grep -Eq '^ +Partition Name:[[:space:]]+boot$' "$scratch/avb-info"; then
    printf 'Expected a Breeze boot image with an unsigned AVB boot footer.\n' >&2
    exit 1
fi

python3 "$boot_tools/unpack_bootimg.py" --boot_img "$boot_img" --out "$scratch/original" \
    --format=mkbootimg -0 > "$scratch/boot-args"
mapfile -d '' -t boot_args < "$scratch/boot-args"
mapfile -t boot_props < <(sed -nE "s/^ +Prop: (com\.android\.build\.boot\.[^ ]+) -> '(.*)'$/\1:\2/p" "$scratch/avb-info")
avb_args=()
for prop in "${boot_props[@]}"; do
    avb_args+=(--prop "$prop")
done

make_args=(-C "$kernel_dir" O="$out_dir" ARCH=arm64 LLVM=1 LLVM_IAS=1 LOCALVERSION=)
make "${make_args[@]}" breeze_defconfig
make "${make_args[@]}" -j "${JOBS:-$(nproc)}" Image

kernel="$out_dir/arch/arm64/boot/Image"
for index in "${!boot_args[@]}"; do
    if [[ "${boot_args[index]}" == --kernel ]]; then
        boot_args[index+1]=$kernel
    fi
done
python3 "$boot_tools/mkbootimg.py" "${boot_args[@]}" --output "$scratch/boot.img"
python3 "$avbtool" add_hash_footer --image "$scratch/boot.img" --partition_name boot \
    --partition_size "$(stat -c '%s' "$boot_img")" --hash_algorithm sha256 "${avb_args[@]}"
python3 "$avbtool" verify_image --image "$scratch/boot.img"
mv -- "$scratch/boot.img" "$out_dir/breeze-oss-boot.img"
sha256sum "$out_dir/breeze-oss-boot.img"
