#!/bin/sh
# Build both images from the working trees and load them into Kind.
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

    mkdir "$WORK/$name"
    rsync -a \
        --exclude .git --exclude .venv --exclude '.env*' --exclude __pycache__ \
        --exclude .pytest_cache --exclude .ruff_cache --exclude .coverage \
        --exclude .nicegui --exclude certs \
        "$source/" "$WORK/$name/"

    docker build -t "scribe-$name:$TAG" "$WORK/$name"
    docker save -o "$WORK/$name.tar" "scribe-$name:$TAG"
    kind load image-archive "$WORK/$name.tar" --name "$CLUSTER"
}

build backend "${BACKEND_DIR:-$HERE/../../scribe-backend}"
build ui "${UI_DIR:-$HERE/../../scribe-ui}"
