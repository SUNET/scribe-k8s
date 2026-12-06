#!/bin/sh
# Create the secrets the manifests expect, from the .env files of the two
# applications. They never go into git; run this once before the first sync,
# and again after changing a .env.
set -eu

NAMESPACE=${NAMESPACE:-scribe}
HERE=$(cd "$(dirname "$0")" && pwd)
BACKEND=${BACKEND_DIR:-$HERE/../../scribe-backend}
UI=${UI_DIR:-$HERE/../../scribe-ui}

# The backend's virtualenv has python-dotenv.
PYTHON=$BACKEND/.venv/bin/python
[ -x "$PYTHON" ] || PYTHON=python3

kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -

# Keep the database password if there is one: the data volume was
# initialised with it.
if kubectl -n "$NAMESPACE" get secret scribe-postgres >/dev/null 2>&1; then
    PASSWORD=$(kubectl -n "$NAMESPACE" get secret scribe-postgres \
        -o jsonpath='{.data.POSTGRES_PASSWORD}' | base64 -d)
else
    PASSWORD=$(openssl rand -hex 16)
    kubectl -n "$NAMESPACE" create secret generic scribe-postgres \
        --from-literal=POSTGRES_PASSWORD="$PASSWORD"
fi

# API_DATABASE_URL and API_FILE_STORAGE_DIR are decided by the cluster.
"$PYTHON" "$HERE/env_to_secret.py" scribe-backend-env "$BACKEND/.env" \
    --drop API_DATABASE_URL --drop API_FILE_STORAGE_DIR \
    --set "API_DATABASE_URL=postgresql+psycopg2://scribe:$PASSWORD@scribe-postgres:5432/scribe" \
    | kubectl -n "$NAMESPACE" apply -f -

# Dropped here because base/ui.yaml sets them for the cluster.
"$PYTHON" "$HERE/env_to_secret.py" scribe-ui-env "$UI/.env" \
    --drop API_URL --drop OIDC_APP_REFRESH_ROUTE --drop OIDC_APP_EXCHANGE_ROUTE \
    --drop HTTPS_ONLY_COOKIES \
    | kubectl -n "$NAMESPACE" apply -f -
