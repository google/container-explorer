#!/usr/bin/env bash
#
# Build a Debian source package (with vendored Go modules)
# for container-explorer from a clean git archive.
#
set -euo pipefail

PKG_NAME="container-explorer"
VERSION=""
EXPLICIT_VERSION=0
DISTRO="resolute"
PPA_REVISION="1ppa1"
GIT_REF="HEAD"
OUTPUT_DIR="../dpkg-build"
EXPLICIT_OUTPUT_DIR=0
ORIG_TAR_INPUT=""
ORIG_CHANGES_MODE=""
UNSIGNED=0
BUILD_BINARY=0
GPG_KEY=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Build a vendored Debian source package.

Options:
  --version VER         Upstream version (default: parsed from cmd/main.go at --ref, or from --orig-tar)
  --distro SUITE        Target Ubuntu series (default: ${DISTRO})
  --ppa-revision REV    Debian/PPA revision suffix (default: ${PPA_REVISION})
  --ref GIT_REF         Git ref to archive (default: ${GIT_REF})
  --output-dir DIR      Output directory for .dsc/.changes/tarballs (default: ${OUTPUT_DIR} relative to repo root)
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

require_arg() {
  if [[ "$2" -lt 2 || -z "${3:-}" ]]; then
    echo "Error: $1 requires a non-empty argument" >&2
    exit 2
  fi
}

validate_version() {
  local raw="$1"
  local ver="${raw#v}"
  if [[ ! "${ver}" =~ ^[0-9] ]]; then
    echo "Error: invalid upstream Debian version '${raw}' (must start with a digit)" >&2
    exit 1
  fi
  VERSION="${ver}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)      require_arg "$1" $# "${2:-}"; VERSION="$2"; EXPLICIT_VERSION=1; shift 2 ;;
    --distro)       require_arg "$1" $# "${2:-}"; DISTRO="$2"; shift 2 ;;
    --ppa-revision) require_arg "$1" $# "${2:-}"; PPA_REVISION="$2"; shift 2 ;;
    --ref)          require_arg "$1" $# "${2:-}"; GIT_REF="$2"; shift 2 ;;
    --output-dir)   require_arg "$1" $# "${2:-}"; OUTPUT_DIR="$2"; EXPLICIT_OUTPUT_DIR=1; shift 2 ;;
    --orig-tar)     require_arg "$1" $# "${2:-}"; ORIG_TAR_INPUT="$2"; shift 2 ;;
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
    --key)          require_arg "$1" $# "${2:-}"; GPG_KEY="$2"; shift 2 ;;
    --unsigned)     UNSIGNED=1; shift ;;
    --binary)       BUILD_BINARY=1; shift ;;
    -h|--help)      usage; exit 0 ;;
    *)              echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ "${EXPLICIT_VERSION}" -eq 1 ]]; then
  validate_version "${VERSION}"
fi

if [[ -z "${ORIG_CHANGES_MODE}" ]]; then
  if [[ -n "${ORIG_TAR_INPUT}" ]]; then
    ORIG_CHANGES_MODE="sd"
  else
    ORIG_CHANGES_MODE="sa"
  fi
fi

# Resolve user-supplied paths relative to the caller's working directory before cd to REPO_ROOT.
if [[ "${EXPLICIT_OUTPUT_DIR}" -eq 1 && "${OUTPUT_DIR}" != /* ]]; then
  CALLER_PWD="$(pwd)"
  OUTPUT_DIR="${CALLER_PWD%/}/${OUTPUT_DIR}"
fi
if [[ -n "${ORIG_TAR_INPUT}" ]]; then
  if [[ ! -f "${ORIG_TAR_INPUT}" ]]; then
    echo "Error: --orig-tar file not found: ${ORIG_TAR_INPUT}" >&2
    exit 1
  fi
  ORIG_TAR_INPUT="$(cd -- "$(dirname -- "${ORIG_TAR_INPUT}")" && pwd)/$(basename -- "${ORIG_TAR_INPUT}")"
fi

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "${REPO_ROOT}"

REQUIRED_TOOLS=(git tar xz dpkg dpkg-buildpackage dpkg-parsechangelog)
if [[ -z "${ORIG_TAR_INPUT}" || "${BUILD_BINARY}" -eq 1 ]]; then
  REQUIRED_TOOLS+=(go)
fi
for tool in "${REQUIRED_TOOLS[@]}"; do
  if ! command -v "${tool}" >/dev/null 2>&1; then
    echo "Error: required tool '${tool}' not found in PATH" >&2
    exit 1
  fi
done

extract_version() {
  local val
  val="$(sed -nE 's/^[[:space:]]*((const|var)[[:space:]]+)?VERSION[[:space:]]*=[[:space:]]*"([^"]+)".*/\3/p')"
  printf '%s\n' "${val%%$'\n'*}"
}

check_orig_tar_filename() {
  local orig_base="$1"
  local expected_base="${PKG_NAME}_${VERSION}.orig.tar.xz"
  if [[ "${orig_base}" == "${PKG_NAME}_"*.orig.tar.xz && "${orig_base}" != "${expected_base}" ]]; then
    echo "Error: --orig-tar (${orig_base}) does not match expected ${expected_base}; pass --version explicitly if targeting a different upstream version" >&2
    exit 1
  fi
}

check_vendor_copyright() {
  local modules_file="$1"
  local copyright_file="$2"
  local -a patterns=() modules=() uncovered=()
  local mod pat matched

  if [[ ! -f "${modules_file}" ]]; then
    return 0
  fi

  mapfile -t patterns < <(
    awk '
      /^[Ff][Ii][Ll][Ee][Ss]:/ {
        in_files = 1
        sub(/^[Ff][Ii][Ll][Ee][Ss]:[[:space:]]*/, "")
        n = split($0, parts, /[[:space:]]+/)
        for (i = 1; i <= n; i++) {
          if (parts[i] ~ /^vendor\//) print parts[i]
        }
        next
      }
      in_files && /^[[:space:]]+[^[:space:]]/ {
        n = split($0, parts, /[[:space:]]+/)
        for (i = 1; i <= n; i++) {
          if (parts[i] ~ /^vendor\//) print parts[i]
        }
        next
      }
      { in_files = 0 }
    ' "${copyright_file}"
  )

  mapfile -t modules < <(
    awk '
      $1 == "#" && NF >= 2 { cur = $2; next }
      /^#/ || /^[[:space:]]*$/ { next }
      cur != "" && !seen[cur]++ { print cur }
    ' "${modules_file}"
  )

  for mod in "${modules[@]}"; do
    matched=0
    for pat in "${patterns[@]}"; do
      # Intentional unquoted glob match for DEP-5 wildcards (* and ?).
      # Trailing slash avoids single-file overrides or prefix collisions (e.g. user vs userns).
      # shellcheck disable=SC2053
      if [[ "vendor/${mod}/" == ${pat} ]]; then
        matched=1
        break
      fi
    done
    if [[ "${matched}" -eq 0 ]]; then
      uncovered+=("${mod}")
    fi
  done

  if [[ "${#uncovered[@]}" -gt 0 ]]; then
    echo "Error: vendored Go module(s) missing from ${copyright_file}:" >&2
    printf '  - %s\n' "${uncovered[@]}" >&2
    echo "Add matching vendor/<module>/* Files: stanzas (with verified licenses) to config/dpkg/copyright." >&2
    exit 1
  fi
}

mkdir -p "${OUTPUT_DIR}"
OUTPUT_DIR="$(cd "${OUTPUT_DIR}" && pwd)"

EXTRACT_DIR=""
DPKG_TMP_DIR=""
TMP_CHANGELOG=""
cleanup() {
  if [[ -n "${EXTRACT_DIR}" && -d "${EXTRACT_DIR}" ]]; then
    rm -rf "${EXTRACT_DIR}"
  fi
  if [[ -n "${DPKG_TMP_DIR}" && -d "${DPKG_TMP_DIR}" ]]; then
    rm -rf "${DPKG_TMP_DIR}"
  fi
  if [[ -n "${TMP_CHANGELOG}" && -f "${TMP_CHANGELOG}" ]]; then
    rm -f "${TMP_CHANGELOG}"
  fi
}
trap cleanup EXIT

DPKG_CONFIG_DIR=""
DPKG_CONFIG_SOURCE=""
resolve_dpkg_config_dir() {
  if [[ -z "${ORIG_TAR_INPUT}" ]]; then
    if [[ -d "${SRC_DIR}/config/dpkg" ]]; then
      DPKG_CONFIG_DIR="${SRC_DIR}/config/dpkg"
      DPKG_CONFIG_SOURCE="${GIT_REF}:config/dpkg"
      return 0
    fi
  else
    # Pull packaging from GIT_REF rather than inside the reused .orig.tar.xz so
    # committed -1ppa2+ packaging fixes are applied without reading the dirty working tree.
    if [[ "$(git cat-file -t "${GIT_REF}:config/dpkg" 2>/dev/null || true)" == "tree" ]]; then
      DPKG_TMP_DIR="$(mktemp -d "${OUTPUT_DIR}/.dpkg-config.XXXXXX")"
      (umask 022 && git archive --format=tar "${GIT_REF}" config/dpkg | tar -xf - -C "${DPKG_TMP_DIR}")
      DPKG_CONFIG_DIR="${DPKG_TMP_DIR}/config/dpkg"
      DPKG_CONFIG_SOURCE="${GIT_REF}:config/dpkg"
      return 0
    elif [[ -d "${SRC_DIR}/config/dpkg" ]]; then
      echo "[!] Warning: config/dpkg/ not found in ${GIT_REF}; using config/dpkg/ from ${ORIG_TAR_INPUT}" >&2
      DPKG_CONFIG_DIR="${SRC_DIR}/config/dpkg"
      DPKG_CONFIG_SOURCE="${ORIG_TAR_INPUT}:config/dpkg"
      return 0
    fi
  fi

  if [[ -d "${REPO_ROOT}/config/dpkg" ]]; then
    echo "[!] Warning: config/dpkg/ not found in ${GIT_REF}; falling back to working-tree ${REPO_ROOT}/config/dpkg" >&2
    DPKG_CONFIG_DIR="${REPO_ROOT}/config/dpkg"
    DPKG_CONFIG_SOURCE="${REPO_ROOT}/config/dpkg (working tree fallback)"
    return 0
  fi

  echo "Error: config/dpkg/ not found in ${GIT_REF} or ${REPO_ROOT}/config/dpkg" >&2
  exit 1
}

if [[ -n "${ORIG_TAR_INPUT}" ]]; then
  ORIG_TAR_BASE="$(basename -- "${ORIG_TAR_INPUT}")"
  if [[ "${EXPLICIT_VERSION}" -eq 1 ]]; then
    check_orig_tar_filename "${ORIG_TAR_BASE}"
  fi

  echo "[+] Reusing existing ${ORIG_TAR_INPUT}"
  EXTRACT_DIR="$(mktemp -d "${OUTPUT_DIR}/.orig-extract.XXXXXX")"
  if ! tar -xJf "${ORIG_TAR_INPUT}" -C "${EXTRACT_DIR}"; then
    echo "Error: failed to extract --orig-tar as an xz-compressed tar archive: ${ORIG_TAR_INPUT}" >&2
    exit 1
  fi

  mapfile -d '' -t TOP_ENTRIES < <(find "${EXTRACT_DIR}" -mindepth 1 -maxdepth 1 -print0)
  if [[ "${#TOP_ENTRIES[@]}" -eq 0 ]]; then
    echo "Error: --orig-tar archive is empty: ${ORIG_TAR_INPUT}" >&2
    exit 1
  fi

  if [[ "${#TOP_ENTRIES[@]}" -eq 1 && -d "${TOP_ENTRIES[0]}" && ! -L "${TOP_ENTRIES[0]}" ]]; then
    UNPACKED_ROOT="${TOP_ENTRIES[0]}"
    SINGLE_TOP_DIR=1
  else
    UNPACKED_ROOT="${EXTRACT_DIR}"
    SINGLE_TOP_DIR=0
  fi

  TAR_VERSION=""
  if [[ -f "${UNPACKED_ROOT}/cmd/main.go" ]]; then
    TAR_VERSION="$(extract_version < "${UNPACKED_ROOT}/cmd/main.go")"
  fi

  if [[ "${EXPLICIT_VERSION}" -eq 0 ]]; then
    if [[ -z "${TAR_VERSION}" ]]; then
      echo "Error: could not extract VERSION from ${ORIG_TAR_INPUT}:cmd/main.go; pass --version explicitly" >&2
      exit 1
    fi
    validate_version "${TAR_VERSION}"
    check_orig_tar_filename "${ORIG_TAR_BASE}"
  elif [[ -n "${TAR_VERSION}" && "${TAR_VERSION#v}" != "${VERSION}" ]]; then
    echo "[!] Warning: --version (${VERSION}) differs from cmd/main.go VERSION (${TAR_VERSION}) inside ${ORIG_TAR_BASE}" >&2
  fi

  SRC_DIR_NAME="${PKG_NAME}-${VERSION}"
  SRC_DIR="${OUTPUT_DIR}/${SRC_DIR_NAME}"
  ORIG_TAR="${OUTPUT_DIR}/${PKG_NAME}_${VERSION}.orig.tar.xz"
  DEB_VERSION="${VERSION}-${PPA_REVISION}~${DISTRO}"

  rm -rf "${SRC_DIR}"
  if [[ "${SINGLE_TOP_DIR}" -eq 1 ]]; then
    mv -- "${UNPACKED_ROOT}" "${SRC_DIR}"
    rmdir "${EXTRACT_DIR}"
  else
    mv -- "${EXTRACT_DIR}" "${SRC_DIR}"
    chmod 755 "${SRC_DIR}"
  fi
  EXTRACT_DIR=""

  resolve_dpkg_config_dir
  if [[ -f "${SRC_DIR}/vendor/modules.txt" ]]; then
    echo "[+] Checking ${DPKG_CONFIG_SOURCE}/copyright covers vendored modules"
    check_vendor_copyright "${SRC_DIR}/vendor/modules.txt" "${DPKG_CONFIG_DIR}/copyright"
  fi

  if [[ ! "${ORIG_TAR_INPUT}" -ef "${ORIG_TAR}" ]]; then
    rm -f "${ORIG_TAR}"
    cp -- "${ORIG_TAR_INPUT}" "${ORIG_TAR}"
  fi
else
  if [[ "${EXPLICIT_VERSION}" -eq 0 ]]; then
    RAW_VERSION="$(git show "${GIT_REF}:cmd/main.go" | extract_version)"
    if [[ -z "${RAW_VERSION}" ]]; then
      echo "Error: could not extract VERSION from ${GIT_REF}:cmd/main.go; pass --version explicitly" >&2
      exit 1
    fi
    validate_version "${RAW_VERSION}"
  fi

  SRC_DIR_NAME="${PKG_NAME}-${VERSION}"
  SRC_DIR="${OUTPUT_DIR}/${SRC_DIR_NAME}"
  ORIG_TAR="${OUTPUT_DIR}/${PKG_NAME}_${VERSION}.orig.tar.xz"
  DEB_VERSION="${VERSION}-${PPA_REVISION}~${DISTRO}"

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

  resolve_dpkg_config_dir
  if [[ -f "${SRC_DIR}/vendor/modules.txt" ]]; then
    echo "[+] Checking ${DPKG_CONFIG_SOURCE}/copyright covers vendored modules"
    check_vendor_copyright "${SRC_DIR}/vendor/modules.txt" "${DPKG_CONFIG_DIR}/copyright"
  fi

  echo "[+] Creating ${ORIG_TAR} (mtime @${COMMIT_TIME})"
  LC_ALL=C tar -C "${OUTPUT_DIR}" \
    --sort=name \
    --mtime="@${COMMIT_TIME}" \
    --owner=0 --group=0 --numeric-owner \
    -cJf "${ORIG_TAR}" "${SRC_DIR_NAME}"
fi

echo "[+] Copying ${DPKG_CONFIG_SOURCE} to ${SRC_DIR}/debian/"
rm -rf "${SRC_DIR}/debian"
cp -a "${DPKG_CONFIG_DIR}" "${SRC_DIR}/debian"
chmod 755 "${SRC_DIR}/debian/rules"

# Stamp debian/changelog if version, distro, or maintainer identity is customized.
# Rewrite the first stanza in place for sibling per-series builds (same VERSION-PPA_REVISION)
# or maintainer overrides; prepend a new stanza only when VERSION-PPA_REVISION changes.
CHANGELOG_FILE="${SRC_DIR}/debian/changelog"
CURRENT_VER="$(dpkg-parsechangelog -l "${CHANGELOG_FILE}" -S Version)"
CURRENT_DISTRO="$(dpkg-parsechangelog -l "${CHANGELOG_FILE}" -S Distribution)"
CURRENT_MAINTAINER="$(dpkg-parsechangelog -l "${CHANGELOG_FILE}" -S Maintainer)"

TARGET_BASE_VER="${VERSION}-${PPA_REVISION}"
if [[ "${CURRENT_VER}" == *-* ]]; then
  CURRENT_BASE_REV="${CURRENT_VER##*-}"
  CURRENT_BASE_VER="${CURRENT_VER%-*}-${CURRENT_BASE_REV%~*}"
else
  CURRENT_BASE_VER="${CURRENT_VER}"
fi

HAS_MAINTAINER_OVERRIDE=0
if [[ -n "${DEBFULLNAME:-}" || -n "${DEBEMAIL:-}" ]]; then
  HAS_MAINTAINER_OVERRIDE=1
fi

DEFAULT_NAME="container-explorer developers"
DEFAULT_EMAIL="container-explorer-dev@googlegroups.com"
MAINT_RE='^(.*[^[:space:]])[[:space:]]+<([^>]+)>$'
if [[ "${CURRENT_MAINTAINER}" =~ ${MAINT_RE} ]]; then
  DEFAULT_NAME="${BASH_REMATCH[1]}"
  DEFAULT_EMAIL="${BASH_REMATCH[2]}"
fi
MAINTAINER_NAME="${DEBFULLNAME:-${DEFAULT_NAME}}"
MAINTAINER_EMAIL="${DEBEMAIL:-${DEFAULT_EMAIL}}"

if [[ "${CURRENT_VER}" != "${DEB_VERSION}" || "${CURRENT_DISTRO}" != "${DISTRO}" || "${HAS_MAINTAINER_OVERRIDE}" -eq 1 ]]; then
  RFC2822_DATE="$(date -R)"
  NEW_TRAILER=" -- ${MAINTAINER_NAME} <${MAINTAINER_EMAIL}>  ${RFC2822_DATE}"
  TMP_CHANGELOG="$(mktemp)"

  if [[ "${CURRENT_VER}" == "${TARGET_BASE_VER}" || "${CURRENT_BASE_VER}" == "${TARGET_BASE_VER}" ]]; then
    REWRITE_HEADER=0
    if [[ "${CURRENT_VER}" != "${DEB_VERSION}" || "${CURRENT_DISTRO}" != "${DISTRO}" ]]; then
      REWRITE_HEADER=1
    fi
    REWRITE_HEADER="${REWRITE_HEADER}" \
    NEW_HEADER_PREFIX="${PKG_NAME} (${DEB_VERSION}) ${DISTRO}" \
    NEW_TRAILER="${NEW_TRAILER}" \
    awk '
      NR == 1 && ENVIRON["REWRITE_HEADER"] == "1" {
        idx = index($0, ";")
        print ENVIRON["NEW_HEADER_PREFIX"] (idx ? substr($0, idx) : "; urgency=low")
        next
      }
      !done && /^ -- / { print ENVIRON["NEW_TRAILER"]; done = 1; next }
      { print }
    ' "${CHANGELOG_FILE}" > "${TMP_CHANGELOG}"
  else
    if ! dpkg --compare-versions "${DEB_VERSION}" gt "${CURRENT_VER}"; then
      echo "[!] Warning: target version ${DEB_VERSION} is not greater than existing changelog version ${CURRENT_VER}" >&2
    fi
    EXPECTED_HEADER="${PKG_NAME} (${DEB_VERSION}) ${DISTRO}; urgency=low"
    {
      printf '%s\n\n  * Package for Ubuntu %s (%s).\n\n%s\n\n' \
        "${EXPECTED_HEADER}" "${DISTRO}" "${VERSION}" "${NEW_TRAILER}"
      cat "${CHANGELOG_FILE}"
    } > "${TMP_CHANGELOG}"
  fi

  chmod 0644 "${TMP_CHANGELOG}"
  mv "${TMP_CHANGELOG}" "${CHANGELOG_FILE}"
  TMP_CHANGELOG=""
fi

# SRC_DIR is freshly unpacked from git archive or --orig-tar; -nc skips
# debian/rules clean and (with -S) implies --no-check-builddeps (-d) so source
# packages can be built on hosts without target Build-Depends or debhelper.
DPKG_ARGS=(-S -nc "-${ORIG_CHANGES_MODE}")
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
