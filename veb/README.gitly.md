# Gitly's pinned veb module

These production sources are copied from the MIT-licensed `veb` module in
[`vlang/v` at `8c7de742dd9a27d52338ff500cdeefa8c321e9da`](https://github.com/vlang/v/tree/8c7de742dd9a27d52338ff500cdeefa8c321e9da/vlib/veb).
The upstream license is retained in `LICENSE`. Upstream tests, documentation,
and unused submodules are omitted; `veb_livereload.js` is retained because the
module embeds it when live reload is enabled.

V resolves the project-local `veb` directory before its standard library. No
global compiler installation is modified and ordinary `v .` builds include
this module.

## Local compatibility patch

Upstream automatically parses forms before application middleware runs. An OCI
client can send an empty upload-start POST with `Content-Type: application/json`;
the JSON form parser rejects that request before any registry handler can run.
Opaque blob bodies also should not be interpreted as web forms.

The only production changes from the pinned upstream sources are:

- `parse.v`: add an optional `skip_form_parsing(request http.Request) bool`
  application hook and its `parse_form_for_app` adapter.
- `veb_fasthttp.v` and `veb.v`: use that adapter for the HTTP and TLS dispatchers.

Gitly implements the hook for `/v2`, `/v2/` paths, and the signed
`/api/v1/ci/status` callback, whose raw body must be authenticated before JSON
decoding. Other requests use the original parser, including its JSON validation. Authentication, request-size
limits, origin checks, and routing still run normally for registry requests.
The hook does not modify request headers or body bytes.

`raw_body_test.v` covers opaque/empty registry bodies, unchanged ordinary form
handling, and byte preservation. When updating this snapshot, copy from one
explicit upstream commit, reapply the three small adapter changes, preserve the
license, and run the application and registry integration tests. Remove the
local override once the supported upstream V version provides an equivalent
raw-body hook and the same tests pass against it.
