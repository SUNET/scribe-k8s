#!/bin/sh
# Build both images and load them into Kind.
#
# By default each one is built from its working tree, uncommitted changes
# included. BACKEND_REF and UI_REF build from a branch, tag or commit of that
# repository instead, exactly as committed:
#
#     BACKEND_REF=feature_master_election UI_REF=main ./scripts/build-images.sh
#
# The Dockerfiles do `COPY . .` and neither repository has a .dockerignore,
# so building in place would bake .env (OIDC and SMTP secrets) and the host's
# .venv into the image. Build from a clean copy instead.
set -eu

CLUSTER=${CLUSTER:-kind}
TAG=${TAG:-dev}
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

build() {
    name=$1
    source=$2
    ref=$3

    mkdir "$WORK/$name"

    if [ -n "$ref" ]; then
        git -C "$source" archive --format=tar "$ref" | tar -x -C "$WORK/$name"
    else
        rsync -a \
            --exclude .git --exclude .venv --exclude '.env*' --exclude __pycache__ \
            --exclude .pytest_cache --exclude .ruff_cache --exclude .coverage \
            --exclude .nicegui --exclude certs \
            "$source/" "$WORK/$name/"
    fi

    docker build -t "scribe-$name:$TAG" "$WORK/$name"
    docker save -o "$WORK/$name.tar" "scribe-$name:$TAG"
    kind load image-archive "$WORK/$name.tar" --name "$CLUSTER"
}

build backend "${BACKEND_DIR:-$HERE/../../scribe-backend}" "${BACKEND_REF:-}"
build ui "${UI_DIR:-$HERE/../../scribe-ui}" "${UI_REF:-}"
