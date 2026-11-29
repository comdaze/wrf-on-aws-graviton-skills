#!/usr/bin/env bash
# Public validation data for WRF on the shared FSx stack.
#
#   stage-data.sh fetch [--with-conus12km] [--upload s3://bucket/prefix]
#       download and SHA256-check the archives into OUT_DIR (default ./wrf-data-cache); run it
#       where NCAR's site is fast (a global-region EC2 instance or a laptop), optionally upload
#   stage-data.sh stage [--with-conus12km] [--from s3://bucket/prefix]
#       on the cluster (head node): copy the archives to WRF_DATA (default /fsx/wrf-data),
#       check them and unpack. Without --from it downloads from NCAR directly. Each archive is
#       unpacked into a fresh directory and marked with its checksum; an existing directory of
#       the same name that this script did not unpack from the checked archive stops the run.
#
# Archives (NCAR, checked 2026-11-27):
#   matthew_1deg.tar.gz             167 MB  Hurricane Matthew GFS 1 degree, 2016-10-06/08
#   geog_low_res_mandatory.tar.gz   150 MB  WPS static data, low resolution
#   v4.4_bench_conus12km.tar.gz     3.2 GB  CONUS 12 km benchmark (wrfinput/wrfbdy, namelist)
set -Eeuo pipefail

CMD=${1:-}
shift || true
WITH_CONUS=0
UPLOAD_S3=
FROM_S3=
while [[ $# -gt 0 ]]; do
    case "$1" in
        --with-conus12km) WITH_CONUS=1; shift ;;
        --upload) UPLOAD_S3=${2%/}; shift 2 ;;
        --from) FROM_S3=${2%/}; shift 2 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done
for u in "${UPLOAD_S3}" "${FROM_S3}"; do
    [[ -z "${u}" || "${u}" =~ ^s3://[a-z0-9][a-z0-9.-]+(/[A-Za-z0-9!_.*\'()/-]*)?$ ]] || { echo "not an s3:// URI: ${u}" >&2; exit 2; }
done
# --upload writes to S3 and belongs to fetch; --from only reads and belongs to stage
[[ -z "${FROM_S3}" || "${CMD}" == stage ]] || { echo "--from is only valid with stage" >&2; exit 2; }
[[ -z "${UPLOAD_S3}" || "${CMD}" == fetch ]] || { echo "--upload is only valid with fetch" >&2; exit 2; }

FILES=(
    "2d5587f1b8c65c684e49ae4cdbbdfc8f14b99250c35fbd640502f2169afa7c7f matthew_1deg.tar.gz https://www2.mmm.ucar.edu/wrf/TUTORIAL_DATA/matthew_1deg.tar.gz"
    "cbdbcc43554d946a38cbce658b7d563afd7a2889f2c0735b8aa3f2206c7256e7 geog_low_res_mandatory.tar.gz https://www2.mmm.ucar.edu/wrf/src/wps_files/geog_low_res_mandatory.tar.gz"
)
(( WITH_CONUS )) && FILES+=(
    "30110ce5b03b2c93b2f4e8081e24d8c83eb7be7e6bccb657a69b69b2ed953d50 v4.4_bench_conus12km.tar.gz https://www2.mmm.ucar.edu/wrf/users/benchmark/v44/v4.4_bench_conus12km.tar.gz"
)

sha256_of() { if command -v sha256sum >/dev/null; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi; }

get_one() {   # sha name url dir
    local sha=$1 name=$2 url=$3 dir=$4 tmp
    if [[ -s "${dir}/${name}" && "$(sha256_of "${dir}/${name}")" == "${sha}" ]]; then
        echo "OK (cached)  ${name}"; return
    fi
    tmp="${dir}/${name}.part"
    if [[ -n "${FROM_S3}" ]]; then
        aws s3 cp --only-show-errors "${FROM_S3}/${name}" "${tmp}" || { rm -f "${tmp}"; echo "FAIL         ${name}: aws s3 cp from ${FROM_S3} failed" >&2; exit 1; }
    else
        curl -fL --retry 3 -sS -o "${tmp}" "${url}" || { rm -f "${tmp}"; echo "FAIL         ${name}: download failed" >&2; exit 1; }
    fi
    [[ "$(sha256_of "${tmp}")" == "${sha}" ]] || { rm -f "${tmp}"; echo "FAIL         ${name}: checksum mismatch" >&2; exit 1; }
    mv "${tmp}" "${dir}/${name}"
    echo "OK           ${name}"
}

case "${CMD}" in
    fetch)
        OUT_DIR=${OUT_DIR:-./wrf-data-cache}
        mkdir -p "${OUT_DIR}"
        for e in "${FILES[@]}"; do
            read -r sha name url <<< "${e}"
            get_one "${sha}" "${name}" "${url}" "${OUT_DIR}"
            if [[ -n "${UPLOAD_S3}" ]]; then
                echo "uploading    ${name} -> ${UPLOAD_S3}/${name}"
                aws s3 cp --only-show-errors "${OUT_DIR}/${name}" "${UPLOAD_S3}/${name}" && echo "S3 OK        ${name}"
            fi
        done
        ;;
    stage)
        WRF_DATA=${WRF_DATA:-/fsx/wrf-data}
        mkdir -p "${WRF_DATA}/archives"
        for e in "${FILES[@]}"; do
            read -r sha name url <<< "${e}"
            get_one "${sha}" "${name}" "${url}" "${WRF_DATA}/archives"
            # head closes the pipe early; that SIGPIPE must not abort the script
            top=$(set +o pipefail; tar tzf "${WRF_DATA}/archives/${name}" 2>/dev/null | head -n1 | sed 's|^\./||' | cut -d/ -f1)
            [[ "${top}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { echo "FAIL         ${name}: unexpected top directory '${top}'" >&2; exit 1; }
            dest=${WRF_DATA}/${top}
            stamp="${sha}  ${name}"
            if [[ -e "${dest}" || -L "${dest}" ]]; then
                # reuse only a tree this user unpacked from exactly this archive
                if [[ -d "${dest}" && ! -L "${dest}" && "$(stat -c %u "${dest}")" == "$(id -u)" &&
                      "$(cat "${dest}/.staged-from" 2>/dev/null)" == "${stamp}" ]]; then
                    echo "unpacked     ${dest} (already, from the checked ${name})"
                    continue
                fi
                echo "FAIL         ${dest} exists but was not unpacked by this script from the checked ${name}; remove it and rerun" >&2
                exit 1
            fi
            # unpack into a private directory, require exactly the expected top directory, then move it in
            unpack=$(mktemp -d "${WRF_DATA}/.unpack-XXXXXX")
            tar --no-same-owner -xzf "${WRF_DATA}/archives/${name}" -C "${unpack}"
            entries=$(ls -A "${unpack}")
            [[ "${entries}" == "${top}" ]] || { rm -rf "${unpack}"; echo "FAIL         ${name}: expected only ${top}/ in the archive, found: $(echo ${entries} | cut -c1-200)" >&2; exit 1; }
            mv "${unpack}/${top}" "${dest}"
            rmdir "${unpack}"
            echo "${stamp}" > "${dest}/.staged-from"
            echo "unpacked     ${dest}"
        done
        chmod -R a+rX "${WRF_DATA}"
        ;;
    *) sed -n '2,15p' "$0"; exit 2 ;;
esac
