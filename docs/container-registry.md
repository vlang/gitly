# Container registry

Gitly serves its built-in container registry on the same host as the web
application. No separate registry service or enable flag is required. Images
belong to existing Gitly repositories and inherit their visibility and access.

## Push and pull

Create the repository first. Image names use exactly
`{gitly-host}/{owner}/{repository}:{tag}`. For a repository at
`https://git.example.com/alice/app`:

```sh
docker login git.example.com --username alice
# Enter a personal access token at the password prompt.
docker build -t git.example.com/alice/app:latest .
docker push git.example.com/alice/app:latest
docker pull git.example.com/alice/app:latest

# Use the manifest digest reported by push for immutable deployments:
docker pull git.example.com/alice/app@sha256:REPLACE_WITH_MANIFEST_DIGEST
```

Docker schema-2 images and manifest lists, OCI image manifests, and OCI indexes
are supported, including multi-platform images. Manifest bytes and media types
are preserved exactly. Replacing a tag keeps its previous digest available until
explicit deletion or retention removes that content.

Open the repository's **Platform** page to view image tags/digests, protect or
delete manifests, and configure container retention.

## Authentication and permissions

| Operation | Required access |
| --- | --- |
| Public pull | Anonymous access is allowed |
| Private pull | Existing repository read access |
| Push | Developer, Maintainer, or owner |
| Delete, protect, configure retention | Maintainer or owner |

Personal access tokens need `read_repository` for pulls or `write_repository`
for pushes; write scope includes reads. The broader `api` scope also works. Use
your Gitly username and the PAT as the password. Account passwords work when
two-factor authentication is disabled; with two-factor authentication, use a PAT.

Repository deploy tokens use their generated username/secret and corresponding
`read_repository` or `write_repository` scope. They are restricted to their
repository and cannot delete manifests. Expiry, revocation, blocked-user status,
and current repository permissions are checked on requests.

Clients discover a Bearer challenge at `/v2/` and obtain a five-minute token from
`/v2/token`. Tokens grant only requested repository actions the caller is allowed
to perform. Anonymous tokens grant public pulls only. Direct HTTP clients may
also send Basic credentials to repository endpoints. Browser cookies do not
authorize registry operations.

## Protocol operations

Repository paths below start with `/v2/{owner}/{repository}`.

| Method and suffix | Behavior |
| --- | --- |
| `GET`, `HEAD /v2/` | Discovery and authentication (instance root) |
| `POST /blobs/uploads/` | Start upload; returns `Location` and UUID |
| `POST /blobs/uploads/?digest=sha256:...` | Complete blob in one request |
| `PATCH /blobs/uploads/{uuid}` | Append bytes; optional `Content-Range` must match current offset |
| `GET /blobs/uploads/{uuid}` | Read upload offset and location |
| `PUT /blobs/uploads/{uuid}?digest=sha256:...` | Verify and finish; may include a final chunk |
| `DELETE /blobs/uploads/{uuid}` | Cancel upload |
| `GET`, `HEAD /blobs/{digest}` | Fetch/inspect blob; GET supports a single byte range |
| `PUT /manifests/{tag-or-digest}` | Validate and publish manifest/index |
| `GET`, `HEAD /manifests/{tag-or-digest}` | Fetch/inspect exact manifest content |
| `GET /tags/list?n=100&last=previous` | Sorted tags with continuation links |
| `DELETE /manifests/{digest}` | Delete manifest and all its tags in this repository |

Errors use the Distribution JSON envelope. Uploads are repository-associated,
expire after 24 hours, and require write access throughout. A rejected final
digest leaves the upload unchanged for retry. Blob contents are SHA-256 verified;
knowing another repository's digest does not grant access to its bytes.

Manifests must use schema version 2 and a supported media type. Config/layer
descriptors must reference uploaded blobs in the same repository with matching
sizes. Foreign/non-distributable layers with external URLs may omit upload;
Gitly never fetches those URLs. Index descriptors must reference existing
manifests with matching sizes and media types. Retention preserves children of
live indexes. Protected manifests and their tags cannot be replaced or deleted.

## Deployment and storage

Use HTTPS in production and set `cookie_secure` to `true` in `config.json` so
authentication challenges use HTTPS. A reverse proxy must preserve `Host` and
`Authorization`, forward `/v2/` unchanged, and allow the configured upload body
size. Registry requests must not redirect to a web sign-in page.

| Setting | Purpose |
| --- | --- |
| `GITLY_OBJECT_STORAGE_PATH` | Local artifact volume; defaults to `.gitly-objects` under repository storage |
| `GITLY_OBJECT_STORAGE_URL`, `GITLY_OBJECT_STORAGE_TOKEN` | Optional authenticated HTTP object-store adapter |
| `GITLY_MAX_PACKAGE_SIZE_BYTES` | Per-blob/upload limit; default 500 MiB; also sets the HTTP request-body limit, capped at the framework's signed 32-bit length |
| `GITLY_STORAGE_SECRET` | Shared signing secret for tokens across multiple Gitly instances |
| `GITLY_OBJECT_STORAGE_GC_ENABLED` | Opt in to physical blob reclamation during maintenance; defaults to false |

Manifests have an additional 4 MiB limit. Transfers and upload assembly currently
use memory: choose object limits and proxy concurrency to fit the server.
Namespace accounting includes layers and config blobs as well as manifests.
Tag/manifest retention hides selected content immediately. Physical blob
reclamation is disabled by default because the existing collector is not
transactionally synchronized with artifact publication. To reclaim storage,
pause artifact writes across all instances, enable
`GITLY_OBJECT_STORAGE_GC_ENABLED=true`, and run repository housekeeping. Restore
the default before allowing writes again. The collector keeps a 24-hour grace
period and stops if it cannot read a live manifest. Do not enable it during
ordinary concurrent publishing.

Multiple instances must share the database, object storage, and a strong
`GITLY_STORAGE_SECRET`. Without that secret, a single instance uses a random
process-local key; restarting it makes clients obtain fresh tokens. Image data
and upload sessions remain persistent.

## Compatibility boundaries

Image names map to existing `{owner}/{repository}` paths; additional nested image
names are not exposed by the Distribution routes. This does not implement every
Gitea package-registry feature or claim full OCI 1.1 conformance. OCI referrers,
registry-wide catalog enumeration, Docker schema-1 images, and blob deletion
through the Distribution API are not implemented. Cross-repository mounts fall
back to normal uploads. Delete manifests by digest, not by tag.

Gitly includes a pinned local copy of V's `veb` module with an optional raw-body
hook. Registry traffic skips form parsing while ordinary web/API form handling
remains unchanged. This supports clients that start uploads with an empty
`application/json` body. See [`veb/README.gitly.md`](../veb/README.gitly.md) for
the exact upstream source and compatibility patch.

## Verification

Run focused tests with a recent V compiler:

```sh
v -cc gcc -d sqlite -d use_openssl test registry_auth_test.v registry_routes_test.v registry_manifest_test.v registry_gc_test.v platform_suite_test.v
```

The client test starts an isolated local Gitly, creates temporary users/repos/
tokens, and pushes/pulls generated images with `crane`:

```sh
v -cc gcc -d sqlite -d use_openssl -o gitly .
python3 tests/registry_client.py --binary ./gitly --repo . --crane crane
```

Install `crane` separately from its official releases or Go module. The test
needs no Docker daemon and downloads no public image fixtures. An optional
`--docker /path/to/docker` also checks Docker CLI login and manifest inspection.
