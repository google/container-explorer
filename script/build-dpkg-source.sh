#!/usr/bin/env bash
#
# Build a Debian source package (with vendored Go modules)
# for container-explorer from a clean git archive.
#
set -euo pipefail

PKG_NAME="container-explorer"
VERSION=""
DISTRO="resolute"
PPA_REVISION="1ppa1"
GIT_REF="HEAD"
OUTPUT_DIR="../dpkg-build"
ORIG_TAR_INPUT=""
ORIG_CHANGES_MODE=""
UNSIGNED=0
BUILD_BINARY=0
GPG_KEY=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Build a vendored Debian source package for Launchpad GIFT PPA upload.

Options:
  --version VER         Upstream version (default: parsed from cmd/main.go at --ref)
  --distro SUITE        Target Ubuntu series (default: ${DISTRO})
  --ppa-revision REV    Debian/PPA revision suffix (default: ${PPA_REVISION})
  --ref GIT_REF         Git ref to archive (default: ${GIT_REF})
  --output-dir DIR      Output directory for .dsc/.changes/tarballs (default: ${OUTPUT_DIR})
  --orig-tar PATH       Reuse an existing .orig.tar.xz instead of archiving/vendoring
                        (implies -sd unless --include-orig is also passed)
  --include-orig        Include .orig.tar.xz in .changes (-sa; default without --orig-tar)
  --omit-orig           Omit .orig.tar.xz from .changes (-sd; default with --orig-tar)
  --key KEY_ID          GPG key ID passed to dpkg-buildpackage -k
  --unsigned            Do not GPG-sign .dsc/.changes (local testing only)
  --binary              Also run an offline binary build (-b) to test .deb creation
  -h, --help            Show this help message

Environment variables:
  DEBFULLNAME           Uploader name for debian/changelog trailer
  DEBEMAIL              Uploader email for debian/changelog trailer
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)      VERSION="$2"; shift 2 ;;
    --distro)       DISTRO="$2"; shift 2 ;;
    --ppa-revision) PPA_REVISION="$2"; shift 2 ;;
    --ref)          GIT_REF="$2"; shift 2 ;;
    --output-dir)   OUTPUT_DIR="$2"; shift 2 ;;
    --orig-tar)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "Error: --orig-tar requires a PATH argument" >&2
        exit 2
      fi
      ORIG_TAR_INPUT="$2"
      shift 2
      ;;
    --include-orig)
      if [[ "${ORIG_CHANGES_MODE}" == "sd" ]]; then
        echo "Error: --include-orig and --omit-orig are mutually exclusive" >&2
        exit 2
      fi
      ORIG_CHANGES_MODE="sa"
      shift
      ;;
    --omit-orig)
      if [[ "${ORIG_CHANGES_MODE}" == "sa" ]]; then
        echo "Error: --include-orig and --omit-orig are mutually exclusive" >&2
        exit 2
      fi
      ORIG_CHANGES_MODE="sd"
      shift
      ;;
    --key)          GPG_KEY="$2"; shift 2 ;;
    --unsigned)     UNSIGNED=1; shift ;;
    --binary)       BUILD_BINARY=1; shift ;;
    -h|--help)      usage; exit 0 ;;
    *)              echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -z "${ORIG_CHANGES_MODE}" ]]; then
  if [[ -n "${ORIG_TAR_INPUT}" ]]; then
    ORIG_CHANGES_MODE="sd"
  else
    ORIG_CHANGES_MODE="sa"
  fi
fi

# Resolve --orig-tar relative to the caller's working directory before cd to REPO_ROOT.
if [[ -n "${ORIG_TAR_INPUT}" ]]; then
  if [[ ! -f "${ORIG_TAR_INPUT}" ]]; then
    echo "Error: --orig-tar file not found: ${ORIG_TAR_INPUT}" >&2
    exit 1
  fi
  ORIG_TAR_INPUT="$(cd -- "$(dirname -- "${ORIG_TAR_INPUT}")" && pwd)/$(basename -- "${ORIG_TAR_INPUT}")"
fi

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "${REPO_ROOT}"

REQUIRED_TOOLS=(git tar xz dpkg-buildpackage)
if [[ -z "${ORIG_TAR_INPUT}" || "${BUILD_BINARY}" -eq 1 ]]; then
  REQUIRED_TOOLS+=(go)
fi
for tool in "${REQUIRED_TOOLS[@]}"; do
  if ! command -v "${tool}" >/dev/null 2>&1; then
    echo "Error: required tool '${tool}' not found in PATH" >&2
    exit 1
  fi
done

if [[ -z "${VERSION}" ]]; then
  VERSION="$(git show "${GIT_REF}:cmd/main.go" | sed -nE 's/^[[:space:]]*VERSION[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' | head -n 1)"
  if [[ -z "${VERSION}" ]]; then
    echo "Error: could not extract VERSION from ${GIT_REF}:cmd/main.go; pass --version explicitly" >&2
    exit 1
  fi
fi

mkdir -p "${OUTPUT_DIR}"
OUTPUT_DIR="$(cd "${OUTPUT_DIR}" && pwd)"

SRC_DIR_NAME="${PKG_NAME}-${VERSION}"
SRC_DIR="${OUTPUT_DIR}/${SRC_DIR_NAME}"
ORIG_TAR="${OUTPUT_DIR}/${PKG_NAME}_${VERSION}.orig.tar.xz"
DEB_VERSION="${VERSION}-${PPA_REVISION}~${DISTRO}"

EXTRACT_DIR=""
cleanup() {
  if [[ -n "${EXTRACT_DIR}" && -d "${EXTRACT_DIR}" ]]; then
    rm -rf "${EXTRACT_DIR}"
  fi
}
trap cleanup EXIT

if [[ -n "${ORIG_TAR_INPUT}" ]]; then
  ORIG_TAR_BASE="$(basename -- "${ORIG_TAR_INPUT}")"
  EXPECTED_ORIG_BASE="${PKG_NAME}_${VERSION}.orig.tar.xz"
  if [[ "${ORIG_TAR_BASE}" == "${PKG_NAME}_"*.orig.tar.xz && "${ORIG_TAR_BASE}" != "${EXPECTED_ORIG_BASE}" ]]; then
    echo "Error: --orig-tar (${ORIG_TAR_BASE}) does not match expected ${EXPECTED_ORIG_BASE}; pass --version explicitly if targeting a different upstream version" >&2
    exit 1
  fi

  echo "[+] Reusing existing ${ORIG_TAR_INPUT}"
  EXTRACT_DIR="$(mktemp -d "${OUTPUT_DIR}/.orig-extract.XXXXXX")"
  tar -xJf "${ORIG_TAR_INPUT}" -C "${EXTRACT_DIR}"

  mapfile -d '' -t TOP_ENTRIES < <(find "${EXTRACT_DIR}" -mindepth 1 -maxdepth 1 -print0)
  if [[ "${#TOP_ENTRIES[@]}" -eq 0 ]]; then
    echo "Error: --orig-tar archive is empty: ${ORIG_TAR_INPUT}" >&2
    exit 1
  fi

  rm -rf "${SRC_DIR}"
  if [[ "${#TOP_ENTRIES[@]}" -eq 1 && -d "${TOP_ENTRIES[0]}" && ! -L "${TOP_ENTRIES[0]}" ]]; then
    mv -- "${TOP_ENTRIES[0]}" "${SRC_DIR}"
    rmdir "${EXTRACT_DIR}"
  else
    mv -- "${EXTRACT_DIR}" "${SRC_DIR}"
    chmod 755 "${SRC_DIR}"
  fi
  EXTRACT_DIR=""

  if [[ ! "${ORIG_TAR_INPUT}" -ef "${ORIG_TAR}" ]]; then
    rm -f "${ORIG_TAR}"
    cp -- "${ORIG_TAR_INPUT}" "${ORIG_TAR}"
  fi
else
  COMMIT_TIME="$(git log -1 --format=%ct "${GIT_REF}")"
  if [[ -z "${COMMIT_TIME}" ]]; then
    echo "Error: could not determine commit timestamp for ${GIT_REF}" >&2
    exit 1
  fi

  rm -rf "${SRC_DIR}" "${ORIG_TAR}"

  (
    umask 022
    mkdir -p "${SRC_DIR}"

    echo "[+] Archiving ${GIT_REF} into ${SRC_DIR}"
    git archive --format=tar "${GIT_REF}" | tar -xf - -C "${SRC_DIR}"

    echo "[+] Vendoring Go module dependencies into ${SRC_DIR}/vendor"
    cd "${SRC_DIR}" && go mod vendor
  )

  echo "[+] Creating ${ORIG_TAR} (mtime @${COMMIT_TIME})"
  LC_ALL=C tar -C "${OUTPUT_DIR}" \
    --sort=name \
    --mtime="@${COMMIT_TIME}" \
    --owner=0 --group=0 --numeric-owner \
    -cJf "${ORIG_TAR}" "${SRC_DIR_NAME}"
fi

echo "[+] Copying config/dpkg/ to ${SRC_DIR}/debian/"
rm -rf "${SRC_DIR}/debian"
cp -a "${REPO_ROOT}/config/dpkg" "${SRC_DIR}/debian"
chmod 755 "${SRC_DIR}/debian/rules"

# Stamp debian/changelog if version, distro, or maintainer identity is customized.
CHANGELOG_FILE="${SRC_DIR}/debian/changelog"
MAINTAINER_NAME="${DEBFULLNAME:-container-explorer developers}"
MAINTAINER_EMAIL="${DEBEMAIL:-container-explorer-dev@googlegroups.com}"
CURRENT_HEADER="$(head -n 1 "${CHANGELOG_FILE}")"
EXPECTED_HEADER="${PKG_NAME} (${DEB_VERSION}) ${DISTRO}; urgency=low"
if [[ "${CURRENT_HEADER}" != "${EXPECTED_HEADER}" ]] || [[ -n "${DEBFULLNAME:-}" ]] || [[ -n "${DEBEMAIL:-}" ]]; then
  RFC2822_DATE="$(date -R)"
  TMP_CHANGELOG="$(mktemp)"
  {
    printf '%s\n\n  * GIFT PPA package for Ubuntu %s (%s).\n\n -- %s <%s>  %s\n' \
      "${EXPECTED_HEADER}" "${DISTRO}" "${VERSION}" "${MAINTAINER_NAME}" "${MAINTAINER_EMAIL}" "${RFC2822_DATE}"
    if [[ "${CURRENT_HEADER}" != "${EXPECTED_HEADER}" ]]; then
      printf '\n'
      cat "${CHANGELOG_FILE}"
    fi
  } > "${TMP_CHANGELOG}"
  mv "${TMP_CHANGELOG}" "${CHANGELOG_FILE}"
fi

DPKG_ARGS=(-S "-${ORIG_CHANGES_MODE}")
if [[ "${UNSIGNED}" -eq 1 ]]; then
  DPKG_ARGS+=(-us -uc)
elif [[ -n "${GPG_KEY}" ]]; then
  DPKG_ARGS+=("-k${GPG_KEY}")
fi

echo "[+] Building Debian source package (${DEB_VERSION}, -${ORIG_CHANGES_MODE})"
(cd "${SRC_DIR}" && dpkg-buildpackage "${DPKG_ARGS[@]}")

CHANGES_FILE="${OUTPUT_DIR}/${PKG_NAME}_${DEB_VERSION}_source.changes"
echo ""
echo "[+] Source package built successfully:"
ls -lh "${OUTPUT_DIR}/${PKG_NAME}_${VERSION}.orig.tar.xz" \
       "${OUTPUT_DIR}/${PKG_NAME}_${DEB_VERSION}.dsc" \
       "${OUTPUT_DIR}/${PKG_NAME}_${DEB_VERSION}.debian.tar."* \
       "${CHANGES_FILE}"
if [[ "${ORIG_CHANGES_MODE}" == "sd" ]]; then
  echo "[+] Built with -sd: $(basename "${ORIG_TAR}") omitted from $(basename "${CHANGES_FILE}")."
fi

if [[ "${BUILD_BINARY}" -eq 1 ]]; then
  echo ""
  echo "[+] Running offline binary package test build (-b -us -uc)"
  (cd "${SRC_DIR}" && GOPROXY=off GOTOOLCHAIN=local dpkg-buildpackage -b -us -uc)
  echo "[+] Binary package artifacts:"
  ls -lh "${OUTPUT_DIR}/${PKG_NAME}_${DEB_VERSION}_"*.deb
fi

echo ""
if [[ "${UNSIGNED}" -eq 1 ]]; then
  echo "[!] Built unsigned (--unsigned). Re-run without --unsigned before uploading to Launchpad."
else
  echo "[+] Next step (verify in clean Ubuntu ${DISTRO} chroot first, then upload to testing):"
  echo "    dput ppa:gift/testing ${CHANGES_FILE}"
fi
