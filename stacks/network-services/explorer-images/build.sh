#!/bin/bash
# Builds the Platform Explorer images from the refs in images.env plus the
# patches beside this file, and pushes them to ECR. Run by the CodeBuild
# project platform-explorer-images (explorer-images.tf); nothing here is
# specific to CodeBuild but the login.
#
#   IMAGES="api indexer frontend"   which to build (default: all three)
#   REGISTRY=<account>.dkr.ecr.<region>.amazonaws.com
#   Any name from images.env can be set in the environment to override it
#   for one build (a different ref, say).
#
# A tag that already exists in the registry is not built again: tags are
# immutable there, and a tag is made from everything that goes into the
# image.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
while IFS='=' read -r name value; do
  case "$name" in '' | \#*) continue ;; esac
  [ -n "${!name:-}" ] || export "$name=$value"
done < "$here/images.env"

: "${REGISTRY:?REGISTRY is not set}"
IMAGES=${IMAGES:-api indexer frontend}
MIRROR=public.ecr.aws/docker/library   # Docker Hub's official images without Docker Hub's rate limit
region=$(echo "$REGISTRY" | cut -d. -f4)
summary=$(mktemp)

say() { echo "=== $*"; }

# First 8 hex digits of a hash over the named files, in the order given.
inputs_hash() { cat "$@" | sha256sum | cut -c1-8; }

exists() { # repository tag
  aws ecr describe-images --region "$region" --repository-name "platform-explorer/$1" --image-ids "imageTag=$2" >/dev/null 2>&1
}

push() { # repository tag
  docker push --quiet "$REGISTRY/platform-explorer/$1:$2" >/dev/null
  digest=$(aws ecr describe-images --region "$region" --repository-name "platform-explorer/$1" --image-ids "imageTag=$2" --query 'imageDetails[0].imageDigest' --output text)
  echo "built    $REGISTRY/platform-explorer/$1:$2  $digest" >> "$summary"
}

skip() { echo "exists   $REGISTRY/platform-explorer/$1:$2" >> "$summary"; }

# A clean tree of upstream at a ref, with the patches of one image applied.
checkout() { # ref image
  # A ref is a full commit hash, and what is checked out must be that
  # commit: a name could be a tag or branch upstream made since.
  [[ "$1" =~ ^[0-9a-f]{40}$ ]] || { echo "ref '$1' is not a full commit hash: write all 40 characters in images.env" >&2; exit 1; }
  git -C "$src" checkout --quiet --force --detach "$1"
  [ "$(git -C "$src" rev-parse HEAD)" = "$1" ] || { echo "checked out $(git -C "$src" rev-parse HEAD), not $1" >&2; exit 1; }
  git -C "$src" clean --quiet -fdx
  for p in "$here/patches/$2"/*.patch; do
    [ -e "$p" ] || continue
    say "patch $(basename "$p")"
    git -C "$src" apply --index "$p"
  done
}

# Upstream's own Dockerfile must still name the base image ours uses.
same_base() { # upstream-dockerfile image-we-use
  grep -q -E "^FROM ${2%%:*}(:[^ ]+)? " "$1" || { echo "upstream's $1 no longer builds FROM ${2%%:*}: read it and update images.env and our Dockerfile" >&2; exit 1; }
  if ! grep -q -F "FROM $2 " "$1" && [ "${3:-}" = exact ]; then
    echo "upstream's $1 names another version than $2:" >&2; grep '^FROM' "$1" >&2
    echo "update images.env (and our Dockerfile if more than the version changed)" >&2; exit 1
  fi
}

aws ecr get-login-password --region "$region" | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null

src=$(mktemp -d)/platform-explorer
git clone --quiet "$UPSTREAM" "$src"
short() { git -C "$src" rev-parse --short=8 "$1^{commit}"; }

for image in $IMAGES; do
  case "$image" in

    api)
      # Upstream's Dockerfile as it is, from the repository root. Only its
      # base images are fetched from the mirror.
      checkout "$API_REF" api
      tag=$(short "$API_REF")
      patches=$(ls "$here"/patches/api/*.patch 2>/dev/null || true)
      [ -z "$patches" ] || tag="$tag-$(inputs_hash $patches)"
      if exists api "$tag"; then skip api "$tag"; continue; fi
      say "api $tag"
      sed -E "s#^FROM ([a-z]+:)#FROM $MIRROR/\1#" "$src/packages/api/Dockerfile" > "$src/Dockerfile.api"
      [ "$(grep -c "^FROM $MIRROR/" "$src/Dockerfile.api")" = "$(grep -c '^FROM ' "$src/packages/api/Dockerfile")" ]
      # `npm run geoip` asks api.github.com without a token; a shared build
      # address can be over its limit. Try three times, ten minutes apart.
      for attempt in 1 2 3; do
        if docker build --progress=plain -f "$src/Dockerfile.api" -t "$REGISTRY/platform-explorer/api:$tag" "$src"; then break; fi
        [ "$attempt" = 3 ] && { echo "the api image did not build" >&2; exit 1; }
        say "api build failed, attempt $attempt; waiting"
        sleep 600
      done
      push api "$tag"
      ;;

    indexer)
      checkout "$INDEXER_REF" indexer
      same_base "$src/packages/indexer/Dockerfile" "$INDEXER_BUILD_IMAGE" exact
      patches=$(ls "$here"/patches/indexer/*.patch 2>/dev/null || true)
      tag="$(short "$INDEXER_REF")-$(inputs_hash "$here/Dockerfile.indexer" $patches)"
      if exists indexer "$tag"; then skip indexer "$tag"; continue; fi
      say "indexer $tag"
      docker build --progress=plain -f "$here/Dockerfile.indexer" \
        --build-arg "BUILD_IMAGE=$MIRROR/$INDEXER_BUILD_IMAGE" --build-arg "RUN_IMAGE=$MIRROR/$INDEXER_RUN_IMAGE" \
        -t "$REGISTRY/platform-explorer/indexer:$tag" "$src/packages/indexer"
      docker run --rm --entrypoint /bin/sh "$REGISTRY/platform-explorer/indexer:$tag" -c 'ls -la /app/indexer'
      push indexer "$tag"
      ;;

    frontend)
      checkout "$FRONTEND_REF" frontend
      same_base "$src/packages/frontend/Dockerfile" "$FRONTEND_IMAGE"
      patches=$(ls "$here"/patches/frontend/*.patch 2>/dev/null || true)
      hash=$(inputs_hash "$here/Dockerfile.frontend" "$here/frontend/env" "$here/frontend/package-lock.json" $patches)
      ctx="$src/packages/frontend"
      cp "$here/frontend/env" "$ctx/.env"
      cp "$here/frontend/package-lock.json" "$ctx/package-lock.json"
      printf 'legacy-peer-deps=true\n' > "$ctx/.npmrc"
      for network in testnet mainnet; do
        tag="$FRONTEND_VERSION-$hash-$network"
        if exists frontend "$tag"; then skip frontend "$tag"; continue; fi
        say "frontend $tag"
        docker build --progress=plain -f "$here/Dockerfile.frontend" \
          --build-arg "NODE_IMAGE=$MIRROR/$FRONTEND_IMAGE" \
          --build-arg "NEXT_PUBLIC_API_URL=https://api.explorer.$network.networks.dash.org" \
          --build-arg "NEXT_PUBLIC_BASE_URL=https://explorer.$network.networks.dash.org" \
          -t "$REGISTRY/platform-explorer/frontend:$tag" "$ctx"
        push frontend "$tag"
      done
      ;;

    *)
      echo "unknown image $image" >&2; exit 2
      ;;
  esac
done

say "result"
cat "$summary"
