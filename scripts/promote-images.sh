#!/usr/bin/env bash
# Move :latest only after all candidates have valid signatures from this workflow.
set -euo pipefail

: "${GITHUB_REPOSITORY:?}"
: "${GITHUB_REPOSITORY_OWNER:?}"
: "${GITHUB_SHA:?}"
identity="https://github.com/$GITHUB_REPOSITORY/.github/workflows/ci.yml@refs/heads/main"
names=(postgres pg-backup pgbouncer)
images=() digests=()
for name in "${names[@]}"; do
  image="ghcr.io/${GITHUB_REPOSITORY_OWNER,,}/$name"
  verified="$(cosign verify --certificate-identity "$identity" \
    --certificate-oidc-issuer https://token.actions.githubusercontent.com \
    "$image:$GITHUB_SHA")"
  digest="$(jq -er '[.[].critical.image."docker-manifest-digest"] | unique | if length == 1 then .[0] else empty end' <<< "$verified")"
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "invalid digest for $image" >&2; exit 1; }
  signed_digest="$(cosign verify --certificate-identity "$identity" \
    --certificate-oidc-issuer https://token.actions.githubusercontent.com \
    "$image@$digest")"
  jq -e --arg digest "$digest" '[.[].critical.image."docker-manifest-digest"] | unique == [$digest]' \
    <<< "$signed_digest" >/dev/null
  images+=("$image")
  digests+=("$digest")
done

metadata="$(mktemp)"
trap 'rm -f "$metadata"' EXIT
for i in "${!images[@]}"; do
  docker buildx imagetools create --prefer-index=false \
    --metadata-file "$metadata" --tag "${images[i]}:latest" \
    "${images[i]}@${digests[i]}"
  promoted="$(jq -r '."containerimage.descriptor".digest' "$metadata")"
  [ "$promoted" = "${digests[i]}" ] || { echo "promotion changed digest for ${images[i]}" >&2; exit 1; }
done
