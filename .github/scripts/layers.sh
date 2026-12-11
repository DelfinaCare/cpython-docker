#!/usr/bin/env bash
# Prints the layer digests, as a JSON array, of the image for PLATFORM in a
# pushed index: layers.sh IMAGE@DIGEST PLATFORM
# The pushed digest is an index (image + attestation manifests); this takes
# the image manifest for PLATFORM and lists its layers.
set -euo pipefail
ref=$1 platform=$2
manifest=$(docker buildx imagetools inspect --raw "$ref" | jq -r --arg p "$platform" '
  [.manifests[] | select(.platform.os + "/" + .platform.architecture == $p)][0].digest')
docker buildx imagetools inspect --raw "${ref%@*}@${manifest}" | jq -c '[.layers[].digest]'
