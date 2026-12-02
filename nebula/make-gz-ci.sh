#!/bin/bash
# Copyright 2026 Open Trust Group. All rights reserved.
#
# Turn a built venus-ci tree into the signed gz-ci image the MT8668 lab board's
# CI boot stack loads from yocto_system_b (OT-267).
#
# venus-ci has no grpower product, so the middle images make-bsp-gz.sh gets from
# `gr-android.py buildroot export_nebula_images` are made here with the tree's
# own mkbootfs, the way build/bootfs/BUILD.gn makes the qemu-virt ones, with two
# board differences:
#   - the board's MDI (mtkv8-mdi.bin) instead of qemu's;
#   - the board's kernel command line (grpower's mtk8668 cmdline.txt) instead
#     of the qemu-virt one, which only places QEMU's display and touch devices.
# venus-ci's feature set (build/bootfs/features-venus-ci.dts: the pci bus with
# virtio block, console, rng and vsock) is not packed as the separate
# bootdata-features item the qemu combo carries. On the board the BSP's dtb is
# already a DEVICETREE item; boot-shim and sysinfo read the first one and the
# kernel the last, so a second item would hide the features from sysinfo and
# replace the kernel's devicetree. The same nodes are enabled in the board dts
# instead -- all but pci-virtio-block, which on the board would hand guests the
# UFS (see the fragment below) -- in this script's copy of the gz kit, together
# with what the board needs to run venus-ci. The kit then packs (adding
# that dtb, patch.system and the PLID) and the BSP signing kit signs, as for
# the venus-hee gz. The signer only knows the image as gz.img, so its mkimage
# name stays "gz". Nothing outside the output directory is modified.
#
# Run from the root of a nebula tree where `fx set-venus venus-ci` and a build
# of zircon (debug and release) and garnet have completed.

set -eo pipefail; [[ "${TRACE}" ]] && set -x

usage() {
  cat >&2 <<EOF
usage: $0 --gz-kit DIR --sign-kit DIR --bsp-project NAME --board-cmdline FILE -o OUT_DIR
          [--feat-ufs] [--python3 PATH] [--sign-platform NAME] [--sign-env-cfg FILE]
          [--nbl-data-block-size BYTES]

  --gz-kit         the BSP's hypervisor prebuilt directory, containing build-gz.sh
  --sign-kit       the BSP's sign-image_v2 directory
  --bsp-project    BSP project passed to build-gz.sh and the signer (e.g. auto8668p1_64_sos)
  --board-cmdline  the board's kernel command line (grpower
                   vendor/product/mtk8668/buildroot_packages/cmdline.txt)
  -o               output directory: gz-ci.img and gz-ci-rel.img, signed, plus unsigned/,
                   and nbl_data.img, the guest images for the board's nbl_data partition
  --feat-ufs       refused: feat_ufs (vmm's virtio-rpmb for guests) needs
                   pci-virtio-block, which gz-ci leaves off (see the dts fragment)
  --python3        Python 3.12 for the signing kit, which ships only 3.12 bytecode
                   (default: python3)
  --sign-platform  signer platform (default: mt6881)
  --sign-env-cfg   signer config inside the kit (default: env_3072.cfg)
  --nbl-data-block-size
                   littlefs block size of nbl_data.img (default 4096, the production
                   format). venus-ci's littlefs server reads it from the superblock;
                   on the board every size up to 1 MiB reads the guest images at
                   the same speed, 64-256 KiB make small files faster (OT-268)
EOF
  exit 1
}

PYTHON3=python3
SIGN_PLATFORM=mt6881
SIGN_ENV_CFG=env_3072.cfg
NBL_DATA_BLOCK_SIZE=4096

while [[ $# -ne 0 ]]; do
  case "$1" in
    --gz-kit) GZ_KIT="$(realpath "$2")"; shift ;;
    --sign-kit) SIGN_KIT="$(realpath "$2")"; shift ;;
    --bsp-project) BSP_PROJECT="$2"; shift ;;
    --board-cmdline) BOARD_CMDLINE="$(realpath "$2")"; shift ;;
    -o) OUT_DIR="$(realpath -m "$2")"; shift ;;
    --feat-ufs)
      echo "error: --feat-ufs: feat_ufs (virtio-rpmb) requires pci-virtio-block, which" \
           "gz-ci leaves off because on the board it gives every non-SOS guest UFS LU2" \
           "read-write; vmm would refuse to start a guest with feat_ufs alone" >&2
      exit 1 ;;
    --python3) PYTHON3="$2"; shift ;;
    --sign-platform) SIGN_PLATFORM="$2"; shift ;;
    --sign-env-cfg) SIGN_ENV_CFG="$2"; shift ;;
    --nbl-data-block-size) NBL_DATA_BLOCK_SIZE="$2"; shift ;;
    *) usage ;;
  esac
  shift
done
[[ -n "${GZ_KIT}" && -n "${SIGN_KIT}" && -n "${BSP_PROJECT}" && -n "${BOARD_CMDLINE}" &&
   -n "${OUT_DIR}" ]] || usage

readonly NEBULA_DIR="$(pwd)"
readonly GN_OUT="${NEBULA_DIR}/out/arm64"
readonly ZIRCON_OUT="${NEBULA_DIR}/out/build-zircon/build-venus-ci"
readonly ZIRCON_REL_OUT="${NEBULA_DIR}/out/build-zircon-release/build-venus-ci"
readonly MKBOOTFS="${NEBULA_DIR}/out/build-zircon/tools/mkbootfs"
# The tbox Linux guest venus-ci's guest tests boot, as the build leaves it.
readonly GUEST_KERNEL="${GN_OUT}/linux/Image"
readonly GUEST_ROOTFS="${NEBULA_DIR}/out/build-linux-rootfs/filesystem.cpio.gz"
[[ -f "${NEBULA_DIR}/build/gn/buildroot_initialize.py" ]] || {
  echo "error: run from the root of a nebula tree" >&2; exit 1; }
grep -qE '^zircon_project *= *"venus-ci"' "${GN_OUT}/args.gn" 2>/dev/null || {
  echo "error: ${GN_OUT} is not a venus-ci build" >&2; exit 1; }
for f in "${MKBOOTFS}" "${ZIRCON_OUT}/zircon.bin" "${ZIRCON_REL_OUT}/zircon.bin"; do
  [[ -f "${f}" ]] || { echo "error: ${f} not found; build zircon (debug and release)" >&2; exit 1; }
done
for f in "${GUEST_KERNEL}" "${GUEST_ROOTFS}"; do
  [[ -f "${f}" ]] || { echo "error: ${f} not found; build venus-ci's guest kernel and rootfs" >&2; exit 1; }
done
[[ -x "${GZ_KIT}/build-gz.sh" ]] || { echo "error: ${GZ_KIT}/build-gz.sh not found" >&2; exit 1; }
[[ -f "${GZ_KIT}/nebula/dts/${BSP_PROJECT}.dts" ]] || {
  echo "error: ${GZ_KIT}/nebula/dts/${BSP_PROJECT}.dts not found" >&2; exit 1; }
[[ -f "${SIGN_KIT}/sign_flow.py" ]] || { echo "error: ${SIGN_KIT}/sign_flow.py not found" >&2; exit 1; }
[[ -f "${BOARD_CMDLINE}" ]] || { echo "error: ${BOARD_CMDLINE} not found" >&2; exit 1; }
"${PYTHON3}" -c 'import sys; sys.exit(sys.version_info[:2] != (3, 12))' || {
  echo "error: ${PYTHON3} is not Python 3.12; the signing kit ships only 3.12 bytecode" >&2; exit 1; }
case "${OUT_DIR}/" in
  "${NEBULA_DIR}/"*) echo "error: -o must not be inside the nebula tree" >&2; exit 1 ;;
esac
# build-gz.sh derives its image directory from the project name the same way.
readonly IC_NAME="mt${BSP_PROJECT:4:4}"

readonly WORK="${OUT_DIR}/work"
readonly MARKER="${OUT_DIR}/.make-gz-ci"
# Only ever delete a previous output of this script, which it marks.
if [[ -e "${OUT_DIR}" ]]; then
  if [[ -f "${MARKER}" ]]; then
    rm -rf "${OUT_DIR}"
  elif [[ -n "$(ls -A "${OUT_DIR}")" ]]; then
    echo "error: ${OUT_DIR} is not empty and was not made by this script; refusing to replace it" >&2
    exit 1
  fi
fi
readonly MIDDLE="${WORK}/middle-images"
mkdir -p "${MIDDLE}" "${OUT_DIR}/unsigned"
touch "${MARKER}"

echo "making middle images with mkbootfs"
# The board command line as a CMDLINE bootdata item (the GN `cmdline` template does the same).
"${MKBOOTFS}" -o "${WORK}/cmdline_mtk8668.bin" -C "${BOARD_CMDLINE}"
for variant in "" "-rel"; do
  # mkbootfs resolves manifest sources against the GN out dir.
  ( cd "${GN_OUT}" &&
    "${MKBOOTFS}" -o "${WORK}/boot_bootfs_mtkv8${variant}.bin" --target=boot \
      "${ZIRCON_OUT}/mtkv8-mdi.bin" "boot.manifest.qemu-virt${variant}" \
      "cmdline${variant:+.rel}.bin" "${WORK}/cmdline_mtk8668.bin" &&
    "${MKBOOTFS}" -o "${MIDDLE}/bootdata-fs${variant}.bin" "${WORK}/boot_bootfs_mtkv8${variant}.bin" \
      "system_bootfs_qemu-virt${variant}.bin" )
done
cp "${ZIRCON_OUT}/mtkv8-boot-shim.bin" "${MIDDLE}/boot-shim.bin"
cp "${ZIRCON_OUT}/zircon.bin" "${MIDDLE}/zircon.bin"
cp "${ZIRCON_REL_OUT}/mtkv8-boot-shim.bin" "${MIDDLE}/boot-shim-rel.bin"
cp "${ZIRCON_REL_OUT}/zircon.bin" "${MIDDLE}/zircon-rel.bin"

readonly KIT="${WORK}/gz-kit"
cp -a "${GZ_KIT}" "${KIT}"
rm -rf "${KIT}/out"
cat >> "${KIT}/nebula/dts/${BSP_PROJECT}.dts" <<'DTS'

/* venus-ci (make-gz-ci.sh): the console takes input. In POLL mode the mtk
 * UART driver never registers its RX interrupt, and getc only reads what that
 * interrupt queues; production can poll because SOS, not nebula, reads the
 * console. interrupts = <0 522 4> in mt8668.dtsi: SPI 522 = IRQ 554. */
&uart {
    workmode = <2>;
};

/* venus-ci (make-gz-ci.sh): nebula's own UFS driver (mt8668_ufs.so) binds to
 * this node, which production leaves disabled. With it the GPT partitions show
 * up as block devices and fshost mounts nbl_data -- littlefs, shipped empty by
 * the BSP -- at /data. Every partition's type GUID is the basic-data GUID, which
 * fshost never formats. */
&ufshci {
    status = "okay";
};

/* venus-ci (make-gz-ci.sh): the feature set of build/bootfs/features-venus-ci.dts,
 * except pci-virtio-block. On real hardware that feature makes vmm open UFS LUN 2
 * -- the whole LU holding every production partition -- read-write as a
 * virtio-block disk for every guest but SOS (InitializePciVirtioBlock in
 * garnet/bin/guest/vmm.cc). On QEMU vmm never attaches UFS at all (that code is
 * inside `if (!is_qemu_platform())`), so venus-ci's guest tests have never had a
 * disk from it. The guests' own block device, test_utils.romfs from
 * setBlockDevice(), needs only the pci bus (InitializeConfiguredBlockDevices). */
&feat_pci_bus {
    status = "okay";
    virtio-rng { };
};

&feat_virtio_console {
    status = "okay";
};

&feat_virtio_vsock {
    status = "okay";
};

/* venus-ci (make-gz-ci.sh): keep nebula's console after a guest starts. The
 * board dts enables disable_uartlog, so vmm turns nebula's UART output off
 * (put_to_uart = false) right after it starts a guest's first vcpu -- the
 * console belongs to SOS in a product. The CI console is nebula's: the shell,
 * the test output and the kernel log all go through it. */
&feat_disable_uartlog {
    status = "disabled";
};
DTS

# The board's guest table and bootloader for venus-ci's guest tests. On QEMU the
# guests run in regions the emulated machine reserves and boot from ramdisks the
# firmware loads; the board has neither. Here each guest runs in a region LK
# publishes under /reserved-memory/acrn_guest_memory_info (mem1 for tbox; mem2,
# from the CI LK, for tbox2), and boots from files on /data -- the board's
# nbl_data partition, littlefs, as in a product:
#   /data/guest/Image.pad64k        64 KiB of zeros, then the Linux Image
#   /data/guest/filesystem.cpio.gz  the guest rootfs
# This script writes them into nbl_data.img, a littlefs image for that
# partition, and CI writes it with gz-ci on every run, so the guest always
# matches this build. The pad is there because the linux protocol takes the
# "kernel" payload's base as the DTB's and enters 0x10000 above it; the dtb
# payload is loaded after the kernel, over the pad. The table keeps venus-ci's
# shape -- tbox at vmid -1, tbox2 at vmid 0, no SOS -- since the tests launch
# by vmid and the manager test expects that (garnet's guest_manager_ci.pb.txt
# says why tbox takes the SOS slot: the crosvm tests). The SOS-slot guest
# needs wdt-sink, which the board dts already enables (&feat_wdt_sink), so it
# gets the managed software watchdog rather than the board's. As on QEMU,
# tbox2 runs tbox2_test.lua, the test configuration with the
# federated-learning aggregator's identity disk in place of the edge's, so the
# two guests hold different keys; venus-ci's system bootfs carries it beside
# tbox_test.lua. The two configs go into patch.system, which
# build-gz.sh packs before venus-ci's system bootfs, so they replace
# venus-ci's copies of the same paths.
cat > "${KIT}/${BSP_PROJECT}/guest_manager_ci.pb.txt" <<'PB'
# venus-ci guest table for the MT8668 board (make-gz-ci.sh).
guest_configs {
  vmid: -1,
  name: "tbox",
  default_cfg: "tbox_test.lua",
  bootloader: "tbox_board_bootloader.pb.txt",
  memory_path: "/reserved-memory//acrn_guest_memory_info/mem1",
  auto_start: false,
  log_level: 0,
}
guest_configs {
  vmid: 0,
  name: "tbox2",
  default_cfg: "tbox2_test.lua",
  bootloader: "tbox_board_bootloader.pb.txt",
  memory_path: "/reserved-memory//acrn_guest_memory_info/mem2",
  auto_start: false,
  log_level: 0,
}
PB
cat > "${KIT}/${BSP_PROJECT}/tbox_board_bootloader.pb.txt" <<'PB'
protocol: "linux"

payload {
    name: "kernel",
    filepath: "/data/guest/Image.pad64k";
    offset: 0x0,
}

payload {
    name: "rootfs",
    filepath: "/data/guest/filesystem.cpio.gz";
    offset: 0x4000000,
}

payload {
    name: "dtb",
    filepath: "/pkg/data/tbox_test_dtb";
    offset: 0x0,
}
PB
# The kit's rproc.pb.txt is the BSP's: it pairs vmid 1 with vmid 0 (Android
# there, tbox2 here) and asks for IPI-affinity interrupts, which the vmm writes
# as 4 cells while tbox_dts's GIC takes 3, so the guest's rproc driver fails
# to map its interrupts and BUG()s at boot. The test guests use venus-ci's
# table instead: each vmid hosts one rproc with nebula as the remote.
readonly CI_RPROC="${NEBULA_DIR}/garnet/bin/guest/sos/qemu/rproc.pb.txt"
[[ -f "${CI_RPROC}" ]] || { echo "error: ${CI_RPROC} not found" >&2; exit 1; }
cp "${CI_RPROC}" "${KIT}/${BSP_PROJECT}/rproc.pb.txt"
# build-gz.sh writes patch.system.manifest from a fixed list; add the two
# configs after its last entry, in this copy of the kit only.
readonly PATCH_ANCHOR='data/sos_bootloader.pb.txt=$PROJECT/sos_bootloader.pb.txt'
grep -qxF "${PATCH_ANCHOR}" "${KIT}/build-gz.sh" || {
  echo "error: ${KIT}/build-gz.sh has no '${PATCH_ANCHOR}' line to add the guest files after" >&2; exit 1; }
sed -i "\\|^data/sos_bootloader.pb.txt=\\\$PROJECT/sos_bootloader.pb.txt\$|a\\
data/guest_manager_ci.pb.txt=\$PROJECT/guest_manager_ci.pb.txt\\
data/tbox_board_bootloader.pb.txt=\$PROJECT/tbox_board_bootloader.pb.txt" "${KIT}/build-gz.sh"

readonly IMAGES="${KIT}/nebula/prebuilt-images-${IC_NAME}"
mkdir -p "${IMAGES}"
for variant in "" "-rel"; do
  for image in boot-shim zircon bootdata-fs; do
    cp "${MIDDLE}/${image}${variant}.bin" "${IMAGES}/${image}${variant}.bin"
  done
done

echo "packing with the BSP's build-gz.sh (${BSP_PROJECT})"
( cd "${KIT}" && ./build-gz.sh --project "${BSP_PROJECT}" --no-ddk ) > "${WORK}/build-gz.log" 2>&1 || {
  echo "error: build-gz.sh failed; see ${WORK}/build-gz.log" >&2; exit 1; }
cp "${KIT}/out/gz.img" "${OUT_DIR}/unsigned/gz-ci.img"
cp "${KIT}/out/gz-rel.img" "${OUT_DIR}/unsigned/gz-ci-rel.img"

# The signer only knows the image as gz.img, so each variant is signed under
# that name in turn. PRODUCT_OUT, if set (as in a BSP or Android shell), would
# redirect the signer's input and output away from this copy of the kit.
readonly SIGNER="${WORK}/sign-kit"
cp -a "${SIGN_KIT}" "${SIGNER}"
for variant in "" "-rel"; do
  rm -rf "${SIGNER}/unsigned" "${SIGNER}/out"
  mkdir -p "${SIGNER}/unsigned" "${SIGNER}/out"
  cp "${OUT_DIR}/unsigned/gz-ci${variant}.img" "${SIGNER}/unsigned/gz.img"
  echo "signing gz-ci${variant}.img"
  ( cd "${SIGNER}" && env -u PRODUCT_OUT "${PYTHON3}" sign_flow.py "${SIGN_PLATFORM}" "${BSP_PROJECT}" \
      -env_cfg "${SIGNER}/${SIGN_ENV_CFG}" -target gz.img ) > "${WORK}/sign${variant}.log" 2>&1 || {
    echo "error: signing gz-ci${variant}.img failed; see ${WORK}/sign${variant}.log" >&2; exit 1; }
  cp "${SIGNER}/out/gz-verified.img" "${OUT_DIR}/gz-ci${variant}.img"
done

# nbl_data.img: the guest images on littlefs, made with build/nebula/mklfs and
# this tree's littlefs, in a geometry venus-ci's littlefs server mounts: 4 KiB
# reads and programs over the whole partition, in NBL_DATA_BLOCK_SIZE blocks
# (the server takes the block size from the superblock). NBL_DATA_BYTES is
# nbl_data's size (1 GiB in the MT8668 3OS layout); a different block count
# makes the server refuse the mount. The image ends after its last used block.
readonly NBL_DATA_BYTES=$((1 << 30))
(( NBL_DATA_BLOCK_SIZE >= 4096 && NBL_DATA_BLOCK_SIZE <= (1 << 20) &&
   (NBL_DATA_BLOCK_SIZE & (NBL_DATA_BLOCK_SIZE - 1)) == 0 )) || {
  echo "error: --nbl-data-block-size must be a power of two from 4096 to 1048576" >&2; exit 1; }
readonly NBL_DATA_BLOCKS=$((NBL_DATA_BYTES / NBL_DATA_BLOCK_SIZE))
echo "making nbl_data.img"
cc -O2 -std=gnu99 -I "${NEBULA_DIR}/third_party/littlefs" -o "${WORK}/mklfs" \
  "${NEBULA_DIR}/build/nebula/mklfs/mklfs.c" "${NEBULA_DIR}/third_party/littlefs/lfs.c" \
  "${NEBULA_DIR}/third_party/littlefs/lfs_util.c"
{ head -c 65536 /dev/zero; cat "${GUEST_KERNEL}"; } > "${WORK}/Image.pad64k"
"${WORK}/mklfs" -b "${NBL_DATA_BLOCK_SIZE}" make "${OUT_DIR}/nbl_data.img" "${NBL_DATA_BLOCKS}" guest \
  "${WORK}/Image.pad64k" /guest/Image.pad64k "${GUEST_ROOTFS}" /guest/filesystem.cpio.gz
for f in Image.pad64k filesystem.cpio.gz; do
  src="${WORK}/Image.pad64k"; [[ "$f" == filesystem.cpio.gz ]] && src="${GUEST_ROOTFS}"
  "${WORK}/mklfs" -b "${NBL_DATA_BLOCK_SIZE}" cat "${OUT_DIR}/nbl_data.img" "${NBL_DATA_BLOCKS}" "/guest/$f" |
    cmp - "$src" || {
    echo "error: /guest/$f in nbl_data.img does not read back" >&2; exit 1; }
done

( cd "${OUT_DIR}" && sha256sum gz-ci.img gz-ci-rel.img nbl_data.img unsigned/gz-ci.img \
    unsigned/gz-ci-rel.img > SHA256SUMS )
ls -l "${OUT_DIR}"/gz-ci.img "${OUT_DIR}"/gz-ci-rel.img "${OUT_DIR}"/nbl_data.img
echo "done."
