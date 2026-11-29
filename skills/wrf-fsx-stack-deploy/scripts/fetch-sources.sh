#!/usr/bin/env bash
# Download every source archive pinned in versions.lock, check its SHA256 and optionally
# upload it to the S3 cache that build.sh reads (S3_SRC_URI). Run it where upstream sites
# are fast: an EC2 instance in a global region, or a laptop. Do not run it on a China-region
# build host; direct downloads there run at about 20-60 KB/s.
#
# Usage:
#   [OUT_DIR=./src-cache] ./fetch-sources.sh [--with-compiler]
#   S3_SRC_URI=s3://my-bucket/wrf-stack/src AWS_PROFILE=<profile> AWS_REGION=cn-northwest-1 \
#     ./fetch-sources.sh --with-compiler --upload
#
#   --with-compiler  also fetch Arm Compiler for Linux ${ARM_COMPILER_VERSION} (about 2 GB)
#   --upload         copy each verified file to S3_SRC_URI; objects of the same size are skipped
# Works on Linux and macOS (bash 3.2+, curl, sha256sum or shasum; aws CLI only for --upload).
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/versions.lock"

OUT_DIR=${OUT_DIR:-${PWD}/src-cache}
S3_SRC_URI=${S3_SRC_URI:-}
WITH_COMPILER=0
UPLOAD=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --with-compiler) WITH_COMPILER=1 ;;
        --upload) UPLOAD=1 ;;
        -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done
if [[ "${UPLOAD}" == 1 ]]; then
    [[ -n "${S3_SRC_URI}" ]] || { echo "ERROR: --upload needs S3_SRC_URI, e.g. s3://my-bucket/wrf-stack/src" >&2; exit 2; }
    command -v aws >/dev/null 2>&1 || { echo "ERROR: aws CLI not found" >&2; exit 2; }
fi
mkdir -p "${OUT_DIR}"

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi
}
file_size() { wc -c < "$1" | tr -d ' '; }
curl_progress=(-sS)
[[ -t 2 ]] && curl_progress=(--progress-bar)
aws_region_args=()
[[ -n "${AWS_REGION:-}" ]] && aws_region_args=(--region "${AWS_REGION}")

failures=0
fetch_one() {
    local name=$1 expected=$2 url=$3
    local dest="${OUT_DIR}/${name}" tmp actual
    if [[ -s "${dest}" && ( -z "${expected}" || "$(sha256_of "${dest}")" == "${expected}" ) ]]; then
        echo "OK (cached)  ${name}"
    else
        tmp="${dest}.part.$$"
        echo "DOWNLOAD     ${name} <- ${url%%\?*}"
        if ! curl -fL --retry 3 "${curl_progress[@]}" -o "${tmp}" "${url}"; then
            rm -f "${tmp}"; echo "FAIL         ${name}: download failed"; failures=$((failures + 1)); return
        fi
        actual=$(sha256_of "${tmp}")
        if [[ -z "${expected}" ]]; then
            echo "WARN         ${name}: no pinned checksum; got ${actual}. Check it against Arm's published value, then set ARM_COMPILER_ARCHIVE_SHA256=${actual}"
        elif [[ "${actual}" != "${expected}" ]]; then
            rm -f "${tmp}"; echo "FAIL         ${name}: sha256 ${actual}, expected ${expected}"; failures=$((failures + 1)); return
        fi
        mv "${tmp}" "${dest}"
        echo "OK           ${name}"
    fi
    if [[ "${UPLOAD}" == 1 ]]; then
        local uri="${S3_SRC_URI%/}/${name}" remote_size
        remote_size=$(aws ${aws_region_args[@]+"${aws_region_args[@]}"} s3 ls "${uri}" 2>/dev/null | awk -v n="${name}" '$4 == n {print $3}' || true)
        if [[ "${remote_size}" == "$(file_size "${dest}")" ]]; then
            echo "S3 SKIP      ${name} (same size already at ${S3_SRC_URI%/}/)"
        elif aws ${aws_region_args[@]+"${aws_region_args[@]}"} s3 cp --only-show-errors "${dest}" "${uri}"; then
            echo "S3 OK        ${name}"
        else
            echo "FAIL         ${name}: upload to ${S3_SRC_URI%/}/ failed"; failures=$((failures + 1))
        fi
    fi
}

for entry in "${SOURCE_ARCHIVES[@]}"; do
    name=${entry%%|*}
    rest=${entry#*|}
    fetch_one "${name}" "${rest%%|*}" "${rest#*|}"
done
if [[ "${WITH_COMPILER}" == 1 ]]; then
    fetch_one "arm-compiler-for-linux_${ARM_COMPILER_VERSION}_AmazonLinux-2023_aarch64.tar" \
        "${ARM_COMPILER_ARCHIVE_SHA256:-}" "${ARM_COMPILER_URL}"
fi

echo "OUT_DIR=${OUT_DIR}"
[[ "${UPLOAD}" == 1 ]] && echo "S3_SRC_URI=${S3_SRC_URI}"
echo "FAILURES=${failures}"
(( failures == 0 ))
