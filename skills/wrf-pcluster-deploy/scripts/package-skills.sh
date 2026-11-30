#!/usr/bin/env bash
# Package the three WRF skills (wrf-pcluster-deploy, wrf-fsx-stack-deploy, wrf-run) into one
# tar.gz for the cluster, print its sha256 and optionally upload it to S3. Run it on the machine
# where the skills are installed (Linux or macOS).
#
#   package-skills.sh [-o <file>] [--upload s3://<bucket>/<prefix>/wrf-skills.tgz]
#
#   -o <file>   archive to write (default ./wrf-skills.tgz)
#   --upload    copy the archive to this S3 object (aws CLI; AWS_PROFILE/AWS_REGION as usual)
#   SKILLS_DIR  directory that holds the three skill directories (default: the parent of this
#               skill). Skill directories that are symlinks (an installed skill pointing at a
#               clone) are followed; the archive holds the files, not links.
#
# The archive has one top directory per skill. On the head node, after checking the sha256:
#   mkdir -p /fsx/src/wrf-skills && tar -xzf wrf-skills.tgz -C /fsx/src/wrf-skills --no-same-owner
# The builder-sha256 printed as well is what build-wrf-stack.sh requires in HPC_BUILDER_SHA256 for
# a copy that is not a git checkout. Skill directories may be symlinks; links inside them are refused.
set -Eeuo pipefail

OUT=./wrf-skills.tgz
UPLOAD=
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o) [[ $# -ge 2 ]] || { echo "-o needs a file name" >&2; exit 2; }; OUT=$2; shift 2 ;;
        --upload) [[ $# -ge 2 ]] || { echo "--upload needs an s3:// URI" >&2; exit 2; }; UPLOAD=$2; shift 2 ;;
        -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done
if [[ -n "${UPLOAD}" ]]; then
    [[ "${UPLOAD}" =~ ^s3://[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]/[A-Za-z0-9!_.*\'()/-]*[A-Za-z0-9!_.*\'()-]$ ]] ||
        { echo "--upload: expected s3://<bucket>/<key> naming an object, got ${UPLOAD}" >&2; exit 2; }
fi

HERE=$(cd "$(dirname "$0")" && pwd)
SKILLS_DIR=${SKILLS_DIR:-$(cd "${HERE}/../.." && pwd)}
SKILLS=(wrf-pcluster-deploy wrf-fsx-stack-deploy wrf-run)
for s in "${SKILLS[@]}"; do
    [[ -f "${SKILLS_DIR}/${s}/SKILL.md" ]] || { echo "ERROR: ${SKILLS_DIR}/${s}/SKILL.md not found; set SKILLS_DIR" >&2; exit 1; }
done

sha256_of() { if command -v sha256sum >/dev/null; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi; }

# macOS tar (bsdtar) would add AppleDouble ._ files and extended attributes
export COPYFILE_DISABLE=1
tar_flags=()
if tar --version 2>/dev/null | grep -q bsdtar; then
    tar_flags+=(--no-mac-metadata --no-xattrs)
fi

excludes=(--exclude=.git --exclude=hpc_build --exclude=__pycache__ --exclude='*.pyc' --exclude=.DS_Store --exclude='._*')
# Only a skill directory itself may be a symlink (an installed skill pointing at a clone): it is
# resolved here and its target packed under the skill's name. Inside the skills nothing may be a
# link, so no file from outside the skills (credentials, keys) can end up in the archive.
tar_items=()
for s in "${SKILLS[@]}"; do
    real=$(cd -P "${SKILLS_DIR}/${s}" && pwd)
    [[ "$(basename "${real}")" == "${s}" ]] ||
        { echo "ERROR: ${SKILLS_DIR}/${s} resolves to ${real}; the directory must be named ${s}" >&2; exit 1; }
    link=$(find "${real}" \( -name .git -o -name hpc_build \) -prune -o -type l -print | head -n 1)
    [[ -z "${link}" ]] || { echo "ERROR: ${link} is a symlink; the skills must not contain links (packing would follow it)" >&2; exit 1; }
    tar_items+=(-C "$(dirname "${real}")" "${s}")
done
tmp=$(mktemp "${OUT}.XXXXXX")
work=$(mktemp -d "${TMPDIR:-/tmp}/package-skills.XXXXXX")
trap 'rm -f "${tmp}"; rm -rf "${work}"' EXIT
# no -h: links are not followed (there are none left to follow); no git metadata, build trees,
# caches or editor files
tar -cz ${tar_flags[@]+"${tar_flags[@]}"} "${excludes[@]}" -f "${tmp}" "${tar_items[@]}"
# the archive must hold files and directories only
if tar -tvzf "${tmp}" | grep -q '^[lh]'; then
    echo "ERROR: the archive contains links:" >&2
    tar -tvzf "${tmp}" | grep '^[lh]' | head -n 5 >&2
    exit 1
fi
# builder-sha256 of the packed builder, computed like build-wrf-stack.sh does on the node (file
# names and contents of the builder tree): the build refuses a copy that does not match it
tar -xzf "${tmp}" -C "${work}"
if command -v sha256sum >/dev/null; then sum=(sha256sum); else sum=(shasum -a 256); fi
builder_sha=$(cd "${work}/wrf-fsx-stack-deploy/builder" && find . -path ./hpc_build -prune -o \( -type f -o -type l \) -print0 |
    LC_ALL=C sort -z | xargs -0 "${sum[@]}" | "${sum[@]}" | awk '{print $1}')
[[ "${builder_sha}" =~ ^[0-9a-f]{64}$ ]] || { echo "ERROR: cannot compute the builder sha256" >&2; exit 1; }
chmod 0644 "${tmp}"
mv -f "${tmp}" "${OUT}"
rm -rf "${work}"
trap - EXIT

sha=$(sha256_of "${OUT}")
echo "archive ${OUT} ($(wc -c < "${OUT}" | tr -d ' ') bytes, $(tar -tzf "${OUT}" | grep -vc '/$') files)"
for s in "${SKILLS[@]}"; do
    v=$(awk -F'"' '/^  version:/ {print $2; exit}' "${SKILLS_DIR}/${s}/SKILL.md")
    echo "  ${s} ${v:-unknown}"
done
echo "sha256 ${sha}"
echo "builder-sha256 ${builder_sha}   (export HPC_BUILDER_SHA256=${builder_sha} for build-wrf-stack.sh)"
if [[ -n "${UPLOAD}" ]]; then
    aws s3 cp --only-show-errors "${OUT}" "${UPLOAD}"
    echo "uploaded ${UPLOAD}"
    echo "on the head node: aws s3 cp ${UPLOAD} /tmp/wrf-skills.tgz && echo '${sha}  /tmp/wrf-skills.tgz' | sha256sum -c -"
fi
