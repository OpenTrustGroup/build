#!/bin/bash
# Copyright 2026 Open Trust Group. All rights reserved.
#
# Turn a built nebula tree into the signed gz.img a MediaTek BSP flashes.
#
# The product is GoldenRiver's own (grpower vendor/product/<name>, layered over
# vendor/product/default): grpower's `gr-android.py buildroot
# export_nebula_images` chooses the packages and /boot contents and exports the
# middle images. The BSP's own gz kit (its hypervisor prebuilt: build-gz.sh,
# host tools, dts and guest configs) packs them, and the BSP's signing kit signs
# the result. Nothing outside the output directory is modified: grpower runs
# with a private WORKSPACE_DIR, and both BSP kits are copied before use.
#
# Run from the root of a tree where `fx set-venus <project>` and a build of
# zircon and garnet have completed for the product's zircon_project.

set -eo pipefail; [[ "${TRACE}" ]] && set -x

usage() {
  cat >&2 <<EOF
usage: $0 --grpower DIR --grpower-product NAME --grpower-python PATH
          --gz-kit DIR --sign-kit DIR --bsp-project NAME -o OUT_DIR
          [--python3 PATH] [--sign-platform NAME] [--sign-env-cfg FILE]

  --grpower          a grpower checkout (vendor/product, scripts/devshell/gr-android.py)
  --grpower-product  product in grpower's vendor/product/configs.yml (e.g. mtk8668)
  --grpower-python   Python 3 with grpower's modules (fire, pyyaml) for gr-android.py
  --gz-kit           the BSP's hypervisor prebuilt directory, containing build-gz.sh
  --sign-kit         the BSP's sign-image_v2 directory
  --bsp-project      BSP project passed to build-gz.sh and the signer (e.g. auto8668p1_64_sos)
  -o                 output directory: gz.img and gz-rel.img, signed, plus unsigned/
  --python3          Python 3.12 for the signing kit, which ships only 3.12 bytecode
                     (default: python3)
  --sign-platform    signer platform (default: mt6881)
  --sign-env-cfg     signer config inside the kit (default: env_3072.cfg)

grpower's make_nebula_image also requires \`python\` on PATH to be Python 2.7.
EOF
  exit 1
}

PYTHON3=python3
SIGN_PLATFORM=mt6881
SIGN_ENV_CFG=env_3072.cfg

while [[ $# -ne 0 ]]; do
  case "$1" in
    --grpower) GRPOWER="$(realpath "$2")"; shift ;;
    --grpower-product) GRPOWER_PRODUCT="$2"; shift ;;
    --grpower-python) GRPOWER_PYTHON="$2"; shift ;;
    --gz-kit) GZ_KIT="$(realpath "$2")"; shift ;;
    --sign-kit) SIGN_KIT="$(realpath "$2")"; shift ;;
    --bsp-project) BSP_PROJECT="$2"; shift ;;
    -o) OUT_DIR="$(realpath -m "$2")"; shift ;;
    --python3) PYTHON3="$2"; shift ;;
    --sign-platform) SIGN_PLATFORM="$2"; shift ;;
    --sign-env-cfg) SIGN_ENV_CFG="$2"; shift ;;
    *) usage ;;
  esac
  [[ $# -ge 1 ]] || usage
  shift
done
[[ -n "${GRPOWER}" && -n "${GRPOWER_PRODUCT}" && -n "${GRPOWER_PYTHON}" && -n "${GZ_KIT}" &&
   -n "${SIGN_KIT}" && -n "${BSP_PROJECT}" && -n "${OUT_DIR}" ]] || usage

readonly NEBULA_DIR="$(pwd)"
[[ -f "${NEBULA_DIR}/build/gn/buildroot_initialize.py" ]] || {
  echo "error: run from the root of a nebula tree" >&2; exit 1; }
[[ -f "${GRPOWER}/scripts/devshell/gr-android.py" && -f "${GRPOWER}/vendor/product/configs.yml" ]] || {
  echo "error: ${GRPOWER} is not a grpower checkout" >&2; exit 1; }
[[ -x "${GZ_KIT}/build-gz.sh" ]] || { echo "error: ${GZ_KIT}/build-gz.sh not found" >&2; exit 1; }
[[ -f "${SIGN_KIT}/sign_flow.py" ]] || { echo "error: ${SIGN_KIT}/sign_flow.py not found" >&2; exit 1; }
"${GRPOWER_PYTHON}" -c 'import fire, yaml' 2>/dev/null || {
  echo "error: ${GRPOWER_PYTHON} lacks grpower's modules (fire, pyyaml)" >&2; exit 1; }
python -c 'import sys; sys.exit(sys.version_info[:2] != (2, 7))' 2>/dev/null || {
  echo "error: \`python\` is not Python 2.7, which grpower's make_nebula_image requires" >&2; exit 1; }
"${PYTHON3}" -c 'import sys; sys.exit(sys.version_info[:2] != (3, 12))' || {
  echo "error: ${PYTHON3} is not Python 3.12; the signing kit ships only 3.12 bytecode" >&2; exit 1; }
case "${OUT_DIR}/" in
  "${NEBULA_DIR}/"*|"${GRPOWER}/"*)
    echo "error: -o must not be inside the nebula tree or the grpower checkout" >&2; exit 1 ;;
esac

readonly ZIRCON_PROJECT="$("${GRPOWER_PYTHON}" -c '
import sys, yaml
products = yaml.safe_load(open(sys.argv[1]))
if sys.argv[2] not in products:
    sys.exit("error: product %s is not in %s" % (sys.argv[2], sys.argv[1]))
print(products[sys.argv[2]]["buildroot"]["zircon_project"])
' "${GRPOWER}/vendor/product/configs.yml" "${GRPOWER_PRODUCT}")"
# build-gz.sh derives its image directory from the project name the same way.
readonly IC_NAME="mt${BSP_PROJECT:4:4}"

readonly WORK="${OUT_DIR}/work"
readonly MARKER="${OUT_DIR}/.make-bsp-gz"
# Only ever delete a previous output of this script, which it marks.
if [[ -e "${OUT_DIR}" ]]; then
  if [[ -f "${MARKER}" ]]; then
    rm -rf "${OUT_DIR}"
  elif [[ -n "$(ls -A "${OUT_DIR}")" ]]; then
    echo "error: ${OUT_DIR} is not empty and was not made by this script; refusing to replace it" >&2
    exit 1
  fi
fi
mkdir -p "${WORK}" "${OUT_DIR}/unsigned"
touch "${MARKER}"

# grpower keeps its state (product config, buildroots) under WORKSPACE_DIR;
# point it at a private one so a developer's own grpower workspace is untouched.
readonly GR_WORKSPACE="${WORK}/grpower-workspace"
readonly BUILDROOT="${GR_WORKSPACE}/nebula-ree/buildroot"
mkdir -p "$(dirname "${BUILDROOT}")"

# Export the buildroot. Packages are resolved from the tree's full
# garnet/packages, so every package's artifacts come along and the product
# picks among them later. (export-buildroot gets the same effect from a symlink
# it leaves in the source tree; this does not touch the tree.)
readonly EXPORT_PACKAGES="${WORK}/export-packages"
mkdir -p "${EXPORT_PACKAGES}/garnet"
cp -a "${NEBULA_DIR}/build/nebula/buildroot_packages/." "${EXPORT_PACKAGES}/"
ln -s "${NEBULA_DIR}/garnet/packages" "${EXPORT_PACKAGES}/garnet/packages"
echo "exporting buildroot for ${ZIRCON_PROJECT}"
python3 build/gn/buildroot_initialize.py --nebula-home "${NEBULA_DIR}" \
  --buildroot-home "${BUILDROOT}" --packages-home "${EXPORT_PACKAGES}" \
  --zircon-projects "${ZIRCON_PROJECT}"
# grpower overlays the product onto the buildroot's own packages home and
# resolves from there, so it needs a real copy of garnet/packages in it.
mkdir -p "${BUILDROOT}/build/nebula/buildroot_packages/garnet"
cp -a "${NEBULA_DIR}/garnet/packages" "${BUILDROOT}/build/nebula/buildroot_packages/garnet/packages"

grpower() {
  ( cd "${GRPOWER}" &&
    ROOT_DIR="${GRPOWER}" \
    WORKSPACE_DIR="${GR_WORKSPACE}" \
    WORKSPACE_LOG_DIR="${GR_WORKSPACE}/logs" \
    TRACE="${TRACE:-}" \
    VENDOR_ANDROID_SCRIPTS_DIR="${GRPOWER}/vendor/android/scripts/devshell" \
    PRODUCT_CONFIG_FILE="${GR_WORKSPACE}/.product_config.yml" \
    PRODUCT_ENV_FILE="${GR_WORKSPACE}/.product_env" \
    ANDROID_BSP_DIR="${GR_WORKSPACE}/alps" \
    PATH="${GRPOWER}/scripts/devshell:${PATH}" \
    "${GRPOWER_PYTHON}" scripts/devshell/gr-android.py "$@" )
}
readonly MIDDLE="${WORK}/middle-images"
echo "making ${GRPOWER_PRODUCT} images with grpower"
grpower set-product --product-name "${GRPOWER_PRODUCT}"
grpower buildroot export_nebula_images -o "${MIDDLE}"

readonly KIT="${WORK}/gz-kit"
cp -a "${GZ_KIT}" "${KIT}"
rm -rf "${KIT}/out"
readonly IMAGES="${KIT}/nebula/prebuilt-images-${IC_NAME}"
mkdir -p "${IMAGES}"
for variant in "" "-rel"; do
  for image in boot-shim zircon bootdata-fs; do
    cp "${MIDDLE}/${image}${variant}.bin" "${IMAGES}/${image}${variant}.bin"
  done
done
# No PLID is copied: build-gz.sh writes its own from the kit's
# ${BSP_PROJECT}/product.json, so the BSP decides what board the image claims.

echo "packing with the BSP's build-gz.sh (${BSP_PROJECT})"
( cd "${KIT}" && ./build-gz.sh --project "${BSP_PROJECT}" --no-ddk )
cp "${KIT}/out/gz.img" "${OUT_DIR}/unsigned/gz.img"
cp "${KIT}/out/gz-rel.img" "${OUT_DIR}/unsigned/gz-rel.img"

# The signer only knows the image as gz.img, so each variant is signed under
# that name in turn. PRODUCT_OUT, if set (as in a BSP or Android shell), would
# redirect the signer's input and output away from this copy of the kit.
readonly SIGNER="${WORK}/sign-kit"
cp -a "${SIGN_KIT}" "${SIGNER}"
for variant in "" "-rel"; do
  rm -rf "${SIGNER}/unsigned" "${SIGNER}/out"
  mkdir -p "${SIGNER}/unsigned" "${SIGNER}/out"
  cp "${OUT_DIR}/unsigned/gz${variant}.img" "${SIGNER}/unsigned/gz.img"
  echo "signing gz${variant}.img"
  ( cd "${SIGNER}" && env -u PRODUCT_OUT "${PYTHON3}" sign_flow.py "${SIGN_PLATFORM}" "${BSP_PROJECT}" \
      -env_cfg "${SIGNER}/${SIGN_ENV_CFG}" -target gz.img ) > "${WORK}/sign${variant}.log" 2>&1 || {
    echo "error: signing gz${variant}.img failed; see ${WORK}/sign${variant}.log" >&2; exit 1; }
  cp "${SIGNER}/out/gz-verified.img" "${OUT_DIR}/gz${variant}.img"
done

( cd "${OUT_DIR}" && sha256sum gz.img gz-rel.img unsigned/gz.img unsigned/gz-rel.img > SHA256SUMS )
ls -l "${OUT_DIR}"/gz.img "${OUT_DIR}"/gz-rel.img
echo "done."
