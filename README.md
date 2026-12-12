# scribe-k8s

Kubernetes manifests for [Sunet Scribe](https://github.com/SUNET): the UI
([scribe-ui](https://github.com/SUNET/scribe-ui)), the backend
([scribe-backend](https://github.com/SUNET/scribe-backend)) and PostgreSQL.
They can be applied directly with `kubectl` or deployed with Argo CD.

## Clusters

The manifests in `base/` are plain Kubernetes and Kustomize and run on any
cluster. Each environment gets an overlay in `overlays/` that sets what differs
between them: image names and tags, and how the application is reached.

There are two:

- `overlays/kind`, for a [Kind](https://kind.sigs.k8s.io/) cluster. It uses
  images loaded straight into the cluster and is reached with
  `kubectl port-forward`. Kind is only needed for this overlay, that is to run
  Scribe on a local machine.
- `overlays/prod`, a skeleton for a real cluster: GHCR images, an Ingress with
  TLS, a ReadWriteMany volume for the backend's files, a PodDisruptionBudget
  and network policies. Everything that must be set is marked `CHANGE-ME`; see
  [Production](#production).

The rest of this README describes running it on Kind.

| Component | Replicas | Notes |
|-----------|----------|-------|
| `scribe-ui` | 1 | A NiceGUI page is tied to the pod that rendered it, so more replicas need Redis and sticky sessions. |
| `scribe-backend` | 2 | One pod at a time runs the background jobs (emails, cleanups), chosen with a PostgreSQL advisory lock. |
| `scribe-postgres` | 1 | StatefulSet with a 5Gi volume. |

## Requirements

- A running Kind cluster with a default storage class (Kind's own is enough).
- `kubectl`, `kind`, `docker` (or Podman), `rsync` and `openssl`.
- The `scribe-backend` and `scribe-ui` repositories checked out next to this
  one (`../scribe-backend`, `../scribe-ui`), each with a working `.env`.
  Set `BACKEND_DIR` / `UI_DIR` to use other locations.

## Run it

```sh
# 1. Build both images and load them into Kind.
./scripts/build-images.sh

# 2. Create the namespace and the secrets from the two .env files.
./scripts/create-secrets.sh

# 3. Deploy.
kubectl apply -k overlays/kind

# 4. Wait for it.
kubectl -n scribe get pods -w
```

Postgres starts first, then a one-off `scribe-backend-migrate` Job creates and
migrates the tables, and the backend and UI start after it. Expect a few
backend restarts if the Job has not finished yet.

### Open it

```sh
kubectl -n scribe port-forward svc/scribe-backend 8000:8000
kubectl -n scribe port-forward svc/scribe-ui 8888:8888
```

Browse to <http://localhost:8888>. Both forwards are needed: the browser is
sent to `http://localhost:8000/api/login` to sign in and comes back through
`http://localhost:8000/api/auth`, which must be a redirect URI registered for
your OIDC client.

## Building from a branch

By default each image is built from the working tree of its repository.
`BACKEND_REF` and `UI_REF` build from a branch, tag or commit instead, as
committed:

```sh
BACKEND_REF=feature_master_election UI_REF=develop ./scripts/build-images.sh
kubectl -n scribe rollout restart deploy/scribe-backend deploy/scribe-ui
```

Both images get the tag `dev` and use `imagePullPolicy: IfNotPresent`, so a
rebuilt image is only used after the pods are restarted.

The builds run on a clean copy: neither repository has a `.dockerignore`, and
building in place would put `.env` and the host's `.venv` into the image.

## Container images on GitHub

The images are also built by GitHub Actions in each repository and pushed to
GitHub Container Registry, so on a cluster that can pull from it you do not
have to build anything yourself:

| Image | Built by | Tags |
|-------|----------|------|
| `ghcr.io/sunet/scribe-backend` | `scribe-backend/.github/workflows/ci.yml`, after the tests pass | the short commit SHA, the branch name (`/` becomes `-`), and `latest` on `main` only |
| `ghcr.io/sunet/scribe-ui` | `scribe-ui/.github/workflows/ci.yml`, after the tests pass | the short commit SHA, and `latest`, on `main` only |

The backend builds on every branch. The UI currently builds on `main` only, so
a UI branch has to be built with `scripts/build-images.sh`.

To use them instead of the images built by the script, change `newName` and `newTag` in
`overlays/kind/kustomization.yaml`, for example `ghcr.io/sunet/scribe-backend`
with a branch name or a short SHA, and set `imagePullPolicy` to `Always` if
you use a moving tag such as a branch name. A tag is better for a repeatable
deployment. If the packages are private, the cluster needs an image pull
secret.

## Configuration

Settings come from three places:

- **`base/*.yaml`**: values the cluster decides, in ConfigMaps: the storage
  directory, and the UI's in-cluster `API_URL`, refresh and exchange routes.
- **`.env` files**: everything else, copied into the `scribe-backend-env` and
  `scribe-ui-env` Secrets by `scripts/create-secrets.sh`. Keys the ConfigMaps
  set are left out, since a Secret would override them. The database URL is
  generated with the password of the `scribe-postgres` Secret, which is
  created once and kept.
- **Image defaults** for everything not set above.

Run `scripts/create-secrets.sh` again after changing a `.env`, then restart
the pods. Secrets are never committed (see `.gitignore`).

## Argo CD

`argocd/application.yaml` deploys `overlays/kind` from this repository, with
the Postgres, migration and application resources in sync waves 0, 1 and 2.

```sh
./scripts/create-secrets.sh        # Argo CD does not manage the secrets
kubectl apply -f argocd/application.yaml
```

Argo CD deploys what is pushed to `main`, not your working tree.

## Production

`overlays/prod` is not ready to deploy until these are set, all marked
`CHANGE-ME`:

- **Image tags** (`images:`), a release tag or short SHA of
  `ghcr.io/sunet/scribe-backend` and `scribe-ui`, never `latest`.
- **The public hostname**, in the Ingress and in the backend and UI
  ConfigMaps (`OIDC_REDIRECT_URI`, `OIDC_FRONTEND_URI`, `BRANDING_*_URL`, the
  UI's login and logout routes). Register `https://<host>/api/auth` as a
  redirect URI for the OIDC client. Keep these keys out of the Secrets: a
  Secret overrides a ConfigMap.
- **Storage classes**: a ReadWriteMany class for the backend's files, and one
  with `reclaimPolicy: Retain` for the database, so deleting a claim does not
  delete the data. Or run Postgres outside the cluster and point
  `API_DATABASE_URL` at it.
- **The Ingress class and certificate issuer**, and the ingress controller's
  namespace in `network-policies.yaml`.

The cluster also needs the secrets. `scripts/create-secrets.sh` reads local
`.env` files and is for Kind; in production use Sealed Secrets, SOPS or
External Secrets, and create the `scribe-postgres`, `scribe-backend-env` and
`scribe-ui-env` Secrets (and `ghcr-pull`, for private packages) that way.

Deploy with `argocd/application-prod.yaml`. It follows a git tag instead of
`HEAD` and does not sync by itself, so a push to `main` changes nothing until
you move the tag and sync. Check the result first with
`kubectl kustomize overlays/prod`.

Not covered here: the transcription workers, and the backend's client
certificate check (`API_CLIENT_VERIFICATION_ENABLED`), which is normally on in
production and then needs the worker certificates mounted into the backend.

## Things to know

- **Shared storage.** Uploads and recordings are files under
  `API_FILE_STORAGE_DIR`, and both backend replicas must see the same ones.
  Kind's volumes are local to a node, so the backend pods are required to run
  on the same node (pod affinity). Use a ReadWriteMany volume to spread them.
- **Startup time.** Both images start with `uv run`, which may download
  dependencies each time a pod starts. The probes allow for that.
- **Connections.** Every backend worker has a sync and an async database
  pool, so Postgres runs with `max_connections=300`.

## Troubleshooting

```sh
kubectl -n scribe get pods
kubectl -n scribe logs deploy/scribe-backend
kubectl -n scribe logs job/scribe-backend-migrate
kubectl -n scribe describe pod -l app=scribe-ui
```

- **UI exits with code 132 (illegal instruction).** The locked `cryptography`
  wheel does not run on the CPU of the Kind node. This happened with versions
  47 to 50.0.2 on an aarch64 virtual machine; 51.0.1 worked. Update the lock
  in `scribe-ui` with `uv lock --upgrade-package cryptography` and rebuild.
- **Pods stuck waiting for a secret.** Run `scripts/create-secrets.sh`.
- **Which backend pod runs the background jobs.**
  `kubectl -n scribe logs <pod> | grep "scheduler leader"`.

## Clean up

```sh
kubectl delete -k overlays/kind
kubectl -n scribe delete pvc --all   # also deletes the database and uploads
kubectl delete namespace scribe
```

## License

Apache License 2.0, see [LICENSE](LICENSE) and [NOTICE](NOTICE).
