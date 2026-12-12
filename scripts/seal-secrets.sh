#!/bin/sh
# Seal the secrets for the prod overlay with kubeseal, so they can be
# committed and deployed by Argo CD. The output goes to
# overlays/prod/sealed-secrets/ and is safe in git: only the cluster's Sealed
# Secrets controller can decrypt it.
#
# Needs kubeseal and either a kubeconfig for the cluster or a certificate
# fetched earlier (`kubeseal --fetch-cert > sealed-secrets.pem`, then
# CERT=sealed-secrets.pem). Run it again after changing a .env, then commit.
#
#   BACKEND_ENV / UI_ENV   the .env files to read (default: the .env of
#                          ../scribe-backend and ../scribe-ui). Use files made
#                          for production, not your development ones.
#   POSTGRES_PASSWORD      keep this database password. Without it the script
#                          reads it from the cluster's scribe-postgres-auth
#                          (or the older scribe-postgres) secret, or generates
#                          a new one on the first run.
#   GHCR_USER, GHCR_TOKEN  also seal an image pull secret (ghcr-pull), for
#                          private GHCR packages. The token needs read:packages.
set -eu

NAMESPACE=${NAMESPACE:-scribe}
HERE=$(cd "$(dirname "$0")" && pwd)
BACKEND=${BACKEND_DIR:-$HERE/../../scribe-backend}
UI=${UI_DIR:-$HERE/../../scribe-ui}
BACKEND_ENV=${BACKEND_ENV:-$BACKEND/.env}
UI_ENV=${UI_ENV:-$UI/.env}
OUT=${OUT_DIR:-$HERE/../overlays/prod/sealed-secrets}

command -v kubeseal >/dev/null || { echo "kubeseal not found" >&2; exit 1; }
[ -f "$BACKEND_ENV" ] || { echo "missing $BACKEND_ENV" >&2; exit 1; }
[ -f "$UI_ENV" ] || { echo "missing $UI_ENV" >&2; exit 1; }

# The backend's virtualenv has python-dotenv.
PYTHON=$BACKEND/.venv/bin/python
[ -x "$PYTHON" ] || PYTHON=python3

mkdir -p "$OUT"

# seal_stdin NAME [kubeseal options]: Secret JSON on stdin, SealedSecret YAML
# in $OUT/NAME.yaml.
seal_stdin() {
    name=$1; shift
    kubeseal --format yaml --namespace "$NAMESPACE" "$@" > "$OUT/$name.yaml.tmp"
    mv "$OUT/$name.yaml.tmp" "$OUT/$name.yaml"
    echo "wrote $OUT/$name.yaml" >&2
}

# The database password. The data volume is initialised with it, so a new
# password on a later run would lock the backend out: reuse the old one.
if [ -z "${POSTGRES_PASSWORD:-}" ]; then
    # scribe-postgres-auth is the secret of the CloudNativePG cluster;
    # scribe-postgres is the one of the single-pod setup before it.
    POSTGRES_PASSWORD=$(kubectl -n "$NAMESPACE" get secret scribe-postgres-auth \
        -o jsonpath='{.data.password}' 2>/dev/null | base64 -d) || true
    if [ -n "$POSTGRES_PASSWORD" ]; then
        echo "using the password of the scribe-postgres-auth secret in the cluster" >&2
    else
        POSTGRES_PASSWORD=$(kubectl -n "$NAMESPACE" get secret scribe-postgres \
            -o jsonpath='{.data.POSTGRES_PASSWORD}' 2>/dev/null | base64 -d) || true
        if [ -n "$POSTGRES_PASSWORD" ]; then
            echo "using the password of the scribe-postgres secret in the cluster" >&2
        elif [ -f "$OUT/scribe-postgres-auth.yaml" ] || [ -f "$OUT/scribe-postgres.yaml" ]; then
            echo "A sealed database secret exists in $OUT but its password cannot be read." >&2
            echo "Set POSTGRES_PASSWORD to the one in use, or delete the file to start over" >&2
            echo "(only safe if the database has not been created yet)." >&2
            exit 1
        else
            POSTGRES_PASSWORD=$(openssl rand -hex 16)
        fi
    fi
fi

CERT_ARGS=${CERT:+--cert $CERT}

# The login of the application user, as CloudNativePG expects it.
kubectl create secret generic scribe-postgres-auth --dry-run=client -o json \
    --type=kubernetes.io/basic-auth \
    --from-literal=username=scribe --from-literal=password="$POSTGRES_PASSWORD" \
    | seal_stdin scribe-postgres-auth $CERT_ARGS
# No longer used: the single-pod PostgreSQL is gone.
rm -f "$OUT/scribe-postgres.yaml"

# API_DATABASE_URL and API_FILE_STORAGE_DIR are decided by the cluster.
"$PYTHON" "$HERE/env_to_secret.py" scribe-backend-env "$BACKEND_ENV" \
    --drop API_DATABASE_URL --drop API_FILE_STORAGE_DIR \
    --drop API_DEBUG --drop BRANDING_FRONTEND_URL --drop BRANDING_ADMIN_URL \
    --drop OIDC_FRONTEND_URI --drop OIDC_REDIRECT_URI \
    --set "API_DATABASE_URL=postgresql+psycopg2://scribe:$POSTGRES_PASSWORD@scribe-postgres-rw:5432/scribe" \
    | seal_stdin scribe-backend-env $CERT_ARGS

# Dropped because the ConfigMaps (base/ and overlays/prod) set them.
"$PYTHON" "$HERE/env_to_secret.py" scribe-ui-env "$UI_ENV" \
    --drop API_URL --drop OIDC_APP_REFRESH_ROUTE --drop OIDC_APP_EXCHANGE_ROUTE \
    --drop HTTPS_ONLY_COOKIES --drop OIDC_APP_LOGIN_ROUTE --drop OIDC_APP_LOGOUT_ROUTE \
    | seal_stdin scribe-ui-env $CERT_ARGS

FILES="  - scribe-postgres-auth.yaml
  - scribe-backend-env.yaml
  - scribe-ui-env.yaml"

if [ -n "${GHCR_USER:-}" ] && [ -n "${GHCR_TOKEN:-}" ]; then
    kubectl create secret docker-registry ghcr-pull --dry-run=client -o json \
        --docker-server=ghcr.io --docker-username="$GHCR_USER" \
        --docker-password="$GHCR_TOKEN" \
        | seal_stdin ghcr-pull $CERT_ARGS
    FILES="$FILES
  - ghcr-pull.yaml"
fi

# Wave -1: the secrets exist before Postgres and the migration Job start.
cat > "$OUT/kustomization.yaml" <<EOF
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
$FILES
patches:
  - target:
      kind: SealedSecret
    patch: |-
      apiVersion: bitnami.com/v1alpha1
      kind: SealedSecret
      metadata:
        name: ignored
        annotations:
          argocd.argoproj.io/sync-wave: "-1"
EOF
echo "wrote $OUT/kustomization.yaml" >&2
echo "Next: add '- sealed-secrets' to resources in overlays/prod/kustomization.yaml (once), commit and push." >&2
