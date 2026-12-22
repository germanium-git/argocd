# ArgoCD

## Tips & Tricks

### App can't be deleted

Edit the namespace of argocd, check if there is a finalizer field in the spec, delete that field and the content of the field.

https://stackoverflow.com/questions/71164538/argocd-application-resource-stuck-at-deletion

## Resource requests and limits

Every container sets CPU and memory requests and limits, derived from measured usage. See
[docs/resources.md](docs/resources.md) for the rules and `scripts/resource-report.py` for the report.

## Sync policy

Apps sync **automatically** (`syncPolicy.automated` with `prune` + `selfHeal`): a merge to `main` is
deployed within ~3 minutes, and manual `kubectl` changes to managed objects are reverted.
Review Dependabot PRs before merging: merging = deploying.

Manual sync on purpose:

| App | Why |
|---|---|
| `argocd` | Argo CD manages itself; a bad change could break the tool needed to fix it. |
| `pgsql` | Database: changes (e.g. image bumps) restart PostgreSQL and AWX loses its DB briefly, so sync deliberately. |

Application specs (`apps/*/application.yaml`) are **not** managed by Argo CD (no app-of-apps):
after changing one, apply it with `kubectl apply -f apps/<app>/application.yaml`.

## Apps kept in Git but not deployed

| App | Status |
|---|---|
| `awx-operator` | Not in use, uninstalled and data deleted on 2026-11-18. See [reinstall steps](apps/awx-operator/readme.md#reinstall). |
| `pgsql` | Not in use, served only AWX. See [reinstall steps](apps/pgsql/readme.md#reinstall). |
