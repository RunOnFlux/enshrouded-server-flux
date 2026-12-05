#!/bin/bash
# Does the scheduled run have anything new to publish?
#
#   .github/ci/needs-rebuild.sh <image>
#
# Writes to $GITHUB_OUTPUT:
#   build        true or false
#
# A manual run always builds; a push or a scheduled run only when an input changed. A SCHEDULED run builds only when there is something to
# apply, because every image published as :latest restarts every server running it (FluxOS
# compares each app's tag digest every six hours and soft-redeploys onto a new one, with no
# warning in game), and a rebuild of unchanged inputs still gets a new digest.
#
# This image is built ON a third-party base, sknnr/enshrouded-dedicated-server, pinned by digest
# in the Dockerfile ("moving the base is a deliberate change, tested on a real server, never a
# side effect of a rebuild"), and the Dockerfile does not apt-get upgrade it: Wine is a pinned
# tarball, the game is Wine-run and tested against exactly that userland. So there is no
# "urgent security update" rule here: a rebuild would not apply one, and the base cannot move
# by itself. Security fixes for the base arrive when someone bumps the pin. The one rule:
#
#   pending       commits on main since the published :latest (its org.opencontainers.image.revision
#                 label) that touch the image inputs: the Dockerfile, VERSION, and every path a
#                 COPY/ADD takes. README, tests and .github changes do not count. A published image
#                 with no revision label counts as pending (one extra rebuild, after which it is
#                 labelled). Needs the full git history (actions/checkout fetch-depth: 0).
#   otherwise     nothing: :latest stays, and no server restarts
set -euo pipefail

image="${1:?image}"
out="${GITHUB_OUTPUT:-/dev/stdout}"

# This image takes no package updates on a schedule (the base is pinned by digest in the
# Dockerfile), so a build is never FOR package updates: fresh is always false.
echo "fresh=false" >>"${out}"

# The image inputs: the Dockerfile, VERSION, and every path a COPY/ADD takes.
inputs=(Dockerfile VERSION)
while read -r line; do
  read -ra words <<<"${line}"
  words=("${words[@]:1}")
  sources=()
  for w in "${words[@]}"; do
    [[ "${w}" == --* ]] || sources+=("${w}")
  done
  unset 'sources[${#sources[@]}-1]'
  inputs+=("${sources[@]}")
# (A COPY continued with a trailing backslash is joined first.)
done < <(sed -e ':a' -e '/\\$/{N;s/\\\n/ /;ba}' Dockerfile | grep -E '^(COPY|ADD)[[:space:]]' | grep -v -- '--from=' || true)

# The revision the build records (FLUX_IMAGE_VERSION, the revision label, the commit tag): the
# last commit that touched an input, so a commit to CI, tests or docs builds the image already
# published - which .github/ci/publish-gate.sh refuses to push again.
input_revision="$(git log -1 --format=%H -- "${inputs[@]}")"
[ -n "${input_revision}" ] || input_revision="$(git rev-parse HEAD)"
echo "revision=${input_revision}" >>"${out}"
echo "image inputs last changed in ${input_revision:0:12}"

# A manual run always builds; a push or a scheduled run only when an input changed.
if [ "${GITHUB_EVENT_NAME:-}" = "workflow_dispatch" ] || [ -z "${GITHUB_EVENT_NAME:-}" ]; then
  echo "build=true" >>"${out}"
  echo "a ${GITHUB_EVENT_NAME:-manual} run: building"
  exit 0
fi

# The published :latest, read once. A failed read stops the check: deciding on a guess ("no
# label, so build") would publish on an ordinary week. Only a missing tag or repository reads
# as "nothing published".
published_json=""
published_err="$(mktemp)"
if published_json="$(docker buildx imagetools inspect "${image}:latest" --format '{{json .Image}}' 2>"${published_err}")"; then
  :
elif grep -qiE ': not found$|manifest unknown|repository does not exist' "${published_err}"; then
  published_json='{}'
else
  echo "::error::could not read ${image}:latest from the registry: $(tr '\n' ' ' <"${published_err}")"
  rm -f "${published_err}"
  exit 1
fi
rm -f "${published_err}"

# A label of the published image (one platform, or the amd64 entry of a multi-platform one).
published_label() {
  jq -r --arg k "$1" 'if has("config") then . else ([to_entries[] | select(.key | test("amd64")) | .value][0] // {}) end
                          | .config.Labels[$k] // empty' <<<"${published_json}" || true
}

head_sha="$(git rev-parse HEAD)"
revision="$(published_label org.opencontainers.image.revision)"
pending=false
if [ -z "${revision}" ]; then
  pending=true
  echo "the published image records no revision (built before this check): pending"
elif [ "${revision}" = "${head_sha}" ]; then
  echo "the published image was built from HEAD (${head_sha:0:12})"
elif ! git cat-file -e "${revision}^{commit}" 2>/dev/null; then
  pending=true
  echo "the published revision ${revision:0:12} is not in this checkout's history: pending"
else
  ahead="$(git rev-list --count "${revision}..${head_sha}" -- "${inputs[@]}")"
  if [ "${ahead}" -gt 0 ]; then
    pending=true
    echo "${ahead} commit(s) since the published ${revision:0:12} touch the image inputs (${inputs[*]})"
  else
    echo "no commit since the published ${revision:0:12} touches the image inputs (${inputs[*]})"
  fi
fi
echo "pending=${pending}"

if [ "${pending}" = true ]; then
  echo "build=true" >>"${out}"
else
  echo "nothing new: ${image}:latest stays as it is, and no server restarts"
  echo "build=false" >>"${out}"
fi
