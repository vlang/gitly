// Copyright (c) 2019-2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import crypto.sha256
import net.http
import net.urllib
import veb
import x.json2 as json

// Keep Distribution errors separate from the web/API error envelope. Registry
// clients use the machine-readable code to decide whether to retry an upload.
struct RegistryFailure {
	status  int
	kind    string
	message string
}

fn (failure RegistryFailure) msg() string {
	return failure.message
}

fn (failure RegistryFailure) code() int {
	return failure.status
}

fn registry_failure(status int, kind string, message string) IError {
	return RegistryFailure{ status: status, kind: kind, message: message }
}

struct RegistryErrorDetail {
	code    string
	message string
}

struct RegistryErrorEnvelope {
	errors []RegistryErrorDetail
}

struct RegistryTagsResponse {
	name string
	tags []string
}

// Registry clients send opaque layer bytes and sometimes empty bodies labelled
// application/json. These requests must reach their protocol handlers before a
// web form parser considers them. Signed CI callbacks also authenticate their
// raw body before decoding JSON. Ordinary forms retain veb's parser.
fn (app &App) skip_form_parsing(request http.Request) bool {
	path := request.url.all_before('?')
	return path == '/v2' || path.starts_with('/v2/') || path == '/api/v1/ci/status'
}

fn (mut ctx Context) registry_headers() {
	ctx.set_custom_header('Docker-Distribution-API-Version', 'registry/2.0') or {}
}

fn (mut ctx Context) registry_response(status int, media_type string, body string) veb.Result {
	ctx.registry_headers()
	ctx.res.set_status(unsafe { http.Status(status) })
	ctx.set_content_type(media_type)
	ctx.set_header(.content_length, body.len.str())
	return ctx.ok(if ctx.req.method == .head { '' } else { body })
}

fn (mut ctx Context) registry_error(status int, code string, message string) veb.Result {
	ctx.set_header(.cache_control, 'no-store')
	return ctx.registry_response(status, 'application/json', json.encode(RegistryErrorEnvelope{
		errors: [RegistryErrorDetail{ code: code, message: message }]
	}))
}

fn (mut ctx Context) registry_operation_error(err IError) veb.Result {
	if err is RegistryFailure {
		return ctx.registry_error(err.status, err.kind, err.message)
	}
	// Existing platform helpers are shared with the web dashboard. Translate
	// their expected failures without exposing storage paths or database errors.
	return match err.msg() {
		'container digest mismatch',
		'content-addressed manifest reference does not match its digest' {
			ctx.registry_error(400, 'DIGEST_INVALID', 'provided digest does not match the uploaded content')
		}
		'container upload exceeds the configured size limit', 'object exceeds the configured size limit' {
			ctx.registry_error(413, 'BLOB_UPLOAD_INVALID', 'upload exceeds the configured size limit')
		}
		'namespace storage quota would be exceeded' {
			ctx.registry_error(403, 'DENIED', 'namespace storage quota would be exceeded')
		}
		'container upload not found' {
			ctx.registry_error(404, 'BLOB_UPLOAD_UNKNOWN', 'upload does not exist or has expired')
		}
		'protected container manifest cannot be replaced',
		'protected container manifest cannot be deleted' {
			ctx.registry_error(403, 'DENIED', 'manifest is protected')
		}
		'Developer access is required', 'Maintainer access is required' {
			ctx.registry_error(403, 'DENIED', 'requested operation is not permitted')
		}
		else {
			ctx.registry_error(500, 'UNKNOWN', 'registry operation failed')
		}
	}
}

fn registry_valid_digest(value string) bool {
	if value.len != 71 || !value.starts_with('sha256:') {
		return false
	}
	for ch in value[7..].bytes() {
		if !(ch >= `0` && ch <= `9`) && !(ch >= `a` && ch <= `f`) {
			return false
		}
	}
	return true
}

fn registry_valid_tag(value string) bool {
	if value.len == 0 || value.len > 128 || value[0] == `.` || value[0] == `-` {
		return false
	}
	for ch in value.bytes() {
		if !(ch >= `a` && ch <= `z`) && !(ch >= `A` && ch <= `Z`)
			&& !(ch >= `0` && ch <= `9`) && ch !in [`_`, `.`, `-`] {
			return false
		}
	}
	return true
}

fn registry_valid_reference(value string) bool {
	return registry_valid_digest(value) || registry_valid_tag(value)
}

fn registry_valid_repo_component(value string) bool {
	if value.len == 0 || value.len > 255 || !value[0].is_alnum()
		|| !value[value.len - 1].is_alnum() || value.contains('..') {
		return false
	}
	for ch in value.bytes() {
		if !(ch >= `a` && ch <= `z`) && !(ch >= `0` && ch <= `9`)
			&& ch !in [`_`, `.`, `-`] {
			return false
		}
	}
	return true
}

fn registry_parse_nonnegative(value string) ?i64 {
	if value.len == 0 {
		return none
	}
	mut result := i64(0)
	for ch in value.bytes() {
		if ch < `0` || ch > `9` {
			return none
		}
		digit := i64(ch - `0`)
		if result > (i64(9223372036854775807) - digit) / 10 {
			return none
		}
		result = result * 10 + digit
	}
	return result
}

// Distribution uses inclusive byte offsets without the HTTP "bytes" prefix.
// Accept that prefix too, since older registry clients have sent both forms.
fn registry_content_range_matches(value string, offset i64, size i64) bool {
	if value == '' {
		return true
	}
	range := value.trim_string_left('bytes ')
	parts := range.split('-')
	if parts.len != 2 || size <= 0 {
		return false
	}
	start := registry_parse_nonnegative(parts[0]) or { return false }
	end := registry_parse_nonnegative(parts[1]) or { return false }
	return start == offset && end >= start && end - start == size - 1
}

fn (mut app App) registry_repo(mut ctx Context, username string, repo_name string,
	require_write bool) ?(Repo, GitHttpIdentity) {
	ctx.registry_headers()
	if !registry_valid_repo_component(username) || !registry_valid_repo_component(repo_name)
		|| username.len + repo_name.len + 1 > 255 {
		ctx.registry_error(400, 'NAME_INVALID', 'invalid repository name')
		return none
	}
	repo := app.find_repo_by_name_and_username(repo_name, username) or {
		ctx.registry_error(404, 'NAME_UNKNOWN', 'repository does not exist or is not accessible')
		return none
	}
	identity := app.registry_authenticate(mut ctx, repo, require_write) or { return none }
	return repo, identity
}

fn container_upload_location(repo Repo, uuid string) string {
	return '/v2/${repo.user_name}/${repo.name}/blobs/uploads/${uuid}'
}

fn set_container_upload_headers(mut ctx Context, repo Repo, upload ContainerUpload) {
	ctx.registry_headers()
	ctx.set_custom_header('Location', container_upload_location(repo, upload.uuid)) or {}
	ctx.set_custom_header('Docker-Upload-UUID', upload.uuid) or {}
	last := if upload.size > 0 { upload.size - 1 } else { 0 }
	ctx.set_custom_header('Range', '0-${last}') or {}
}

fn (mut ctx Context) registry_blob_created(repo Repo, blob PlatformBlob) veb.Result {
	ctx.set_custom_header('Location', '/v2/${repo.user_name}/${repo.name}/blobs/sha256:${blob.oid}') or {}
	ctx.set_custom_header('Docker-Content-Digest', 'sha256:${blob.oid}') or {}
	return ctx.registry_response(201, 'application/octet-stream', '')
}

@['/v2/'; get; head]
pub fn (mut app App) oci_registry_ping(mut ctx Context) veb.Result {
	ctx.registry_headers()
	if !app.registry_login(mut ctx) {
		return veb.no_result()
	}
	return ctx.registry_response(200, 'application/json', '{}')
}

@['/v2/:username/:repo_name/blobs/uploads/'; post]
pub fn (mut app App) oci_start_blob_upload(mut ctx Context, username string,
	repo_name string) veb.Result {
	repo, identity := app.registry_repo(mut ctx, username, repo_name, true) or { return veb.no_result() }
	if i64(ctx.req.data.len) > app.package_size_limit() {
		return ctx.registry_error(413, 'BLOB_UPLOAD_INVALID', 'upload exceeds the configured size limit')
	}
	if digest := ctx.query['digest'] {
		if !registry_valid_digest(digest) || digest != 'sha256:${sha256.sum(ctx.req.data.bytes()).hex()}' {
			return ctx.registry_error(400, 'DIGEST_INVALID', 'provided digest does not match the uploaded content')
		}
		blob := app.upload_container_blob_with_access(repo, identity.user_id, identity.access_level,
			ctx.req.data.bytes()) or { return ctx.registry_operation_error(err) }
		return ctx.registry_blob_created(repo, blob)
	}
	// Cross-repository mounts may safely fall back to an upload. Never attach a
	// globally deduplicated blob merely because the caller knows its digest.
	mut upload := app.start_container_upload(repo, identity.user_id, identity.access_level) or {
		return ctx.registry_operation_error(err)
	}
	if ctx.req.data.len > 0 {
		upload = app.append_container_upload(repo, upload.uuid, identity.access_level,
			ctx.req.data.bytes()) or { return ctx.registry_operation_error(err) }
	}
	set_container_upload_headers(mut ctx, repo, upload)
	return ctx.registry_response(202, 'application/octet-stream', '')
}

@['/v2/:username/:repo_name/blobs/uploads/:uuid'; get]
pub fn (mut app App) oci_blob_upload_status(mut ctx Context, username string, repo_name string,
	uuid string) veb.Result {
	repo, _ := app.registry_repo(mut ctx, username, repo_name, true) or { return veb.no_result() }
	upload := app.find_container_upload(repo.id, uuid) or {
		return ctx.registry_error(404, 'BLOB_UPLOAD_UNKNOWN', 'upload does not exist or has expired')
	}
	set_container_upload_headers(mut ctx, repo, upload)
	return ctx.registry_response(204, 'application/octet-stream', '')
}

@['/v2/:username/:repo_name/blobs/uploads/:uuid'; patch]
pub fn (mut app App) oci_append_blob_upload(mut ctx Context, username string, repo_name string,
	uuid string) veb.Result {
	repo, identity := app.registry_repo(mut ctx, username, repo_name, true) or { return veb.no_result() }
	before := app.find_container_upload(repo.id, uuid) or {
		return ctx.registry_error(404, 'BLOB_UPLOAD_UNKNOWN', 'upload does not exist or has expired')
	}
	if !registry_content_range_matches(ctx.get_header(.content_range) or { '' }, before.size,
		i64(ctx.req.data.len)) {
		set_container_upload_headers(mut ctx, repo, before)
		return ctx.registry_error(416, 'BLOB_UPLOAD_INVALID', 'chunk does not match the current upload offset')
	}
	if i64(ctx.req.data.len) > app.package_size_limit() - before.size {
		return ctx.registry_error(413, 'BLOB_UPLOAD_INVALID', 'upload exceeds the configured size limit')
	}
	upload := app.append_container_upload(repo, uuid, identity.access_level, ctx.req.data.bytes()) or {
		return ctx.registry_operation_error(err)
	}
	set_container_upload_headers(mut ctx, repo, upload)
	return ctx.registry_response(202, 'application/octet-stream', '')
}

@['/v2/:username/:repo_name/blobs/uploads/:uuid'; put]
pub fn (mut app App) oci_finish_blob_upload(mut ctx Context, username string, repo_name string,
	uuid string) veb.Result {
	repo, identity := app.registry_repo(mut ctx, username, repo_name, true) or { return veb.no_result() }
	digest := ctx.query['digest'] or { '' }
	if !registry_valid_digest(digest) {
		return ctx.registry_error(400, 'DIGEST_INVALID', 'a valid sha256 digest is required')
	}
	upload := app.find_container_upload(repo.id, uuid) or {
		return ctx.registry_error(404, 'BLOB_UPLOAD_UNKNOWN', 'upload does not exist or has expired')
	}
	if !registry_content_range_matches(ctx.get_header(.content_range) or { '' }, upload.size,
		i64(ctx.req.data.len)) {
		set_container_upload_headers(mut ctx, repo, upload)
		return ctx.registry_error(416, 'BLOB_UPLOAD_INVALID', 'chunk does not match the current upload offset')
	}
	if i64(ctx.req.data.len) > app.package_size_limit() - upload.size {
		return ctx.registry_error(413, 'BLOB_UPLOAD_INVALID', 'upload exceeds the configured size limit')
	}
	blob := app.finish_container_upload(repo, uuid, identity.user_id, identity.access_level,
		digest, ctx.req.data.bytes()) or { return ctx.registry_operation_error(err) }
	return ctx.registry_blob_created(repo, blob)
}

@['/v2/:username/:repo_name/blobs/uploads/:uuid'; delete]
pub fn (mut app App) oci_cancel_blob_upload(mut ctx Context, username string, repo_name string,
	uuid string) veb.Result {
	repo, _ := app.registry_repo(mut ctx, username, repo_name, true) or { return veb.no_result() }
	app.cancel_container_upload(repo.id, uuid) or { return ctx.registry_operation_error(err) }
	return ctx.registry_response(204, 'application/octet-stream', '')
}

@['/v2/:username/:repo_name/blobs/:digest'; head]
pub fn (mut app App) oci_head_blob(mut ctx Context, username string, repo_name string,
	digest string) veb.Result {
	repo, _ := app.registry_repo(mut ctx, username, repo_name, false) or { return veb.no_result() }
	if !registry_valid_digest(digest) {
		return ctx.registry_error(400, 'DIGEST_INVALID', 'a valid sha256 digest is required')
	}
	if !app.repo_has_container_blob(repo.id, digest) {
		return ctx.registry_error(404, 'BLOB_UNKNOWN', 'blob is not present in this repository')
	}
	blob := app.find_platform_blob_by_oid(digest[7..]) or {
		return ctx.registry_error(404, 'BLOB_UNKNOWN', 'blob is not present in this repository')
	}
	ctx.set_content_type('application/octet-stream')
	ctx.set_header(.content_length, blob.size.str())
	ctx.set_custom_header('Docker-Content-Digest', digest) or {}
	ctx.res.set_status(.ok)
	return ctx.ok('')
}

fn registry_download_range(value string, size i64) ?(i64, i64) {
	if !value.starts_with('bytes=') || size <= 0 {
		return none
	}
	parts := value[6..].split('-')
	if parts.len != 2 {
		return none
	}
	if parts[0] == '' {
		suffix := registry_parse_nonnegative(parts[1]) or { return none }
		if suffix == 0 {
			return none
		}
		return if suffix > size { i64(0) } else { size - suffix }, size - 1
	}
	start := registry_parse_nonnegative(parts[0]) or { return none }
	mut end := size - 1
	if parts[1] != '' {
		end = registry_parse_nonnegative(parts[1]) or { return none }
		if end >= size {
			end = size - 1
		}
	}
	if start >= size || end < start {
		return none
	}
	return start, end
}

@['/v2/:username/:repo_name/blobs/:digest'; get]
pub fn (mut app App) oci_get_blob(mut ctx Context, username string, repo_name string,
	digest string) veb.Result {
	repo, _ := app.registry_repo(mut ctx, username, repo_name, false) or { return veb.no_result() }
	if !registry_valid_digest(digest) {
		return ctx.registry_error(400, 'DIGEST_INVALID', 'a valid sha256 digest is required')
	}
	if !app.repo_has_container_blob(repo.id, digest) {
		return ctx.registry_error(404, 'BLOB_UNKNOWN', 'blob is not present in this repository')
	}
	blob := app.find_platform_blob_by_oid(digest[7..]) or {
		return ctx.registry_error(404, 'BLOB_UNKNOWN', 'blob is not present in this repository')
	}
	data := app.load_platform_blob(blob.id) or { return ctx.registry_operation_error(err) }
	ctx.set_custom_header('Docker-Content-Digest', digest) or {}
	ctx.set_header(.accept_ranges, 'bytes')
	if requested_range := ctx.get_header(.range) {
		start, end := registry_download_range(requested_range, i64(data.len)) or {
			ctx.set_header(.content_range, 'bytes */${data.len}')
			return ctx.registry_error(416, 'RANGE_INVALID', 'invalid blob byte range')
		}
		ctx.set_header(.content_range, 'bytes ${start}-${end}/${data.len}')
		return ctx.registry_response(206, 'application/octet-stream', data[int(start)..int(end + 1)].bytestr())
	}
	return ctx.registry_response(200, 'application/octet-stream', data.bytestr())
}

// Preserve Gitly's original direct-upload extension; standard clients use the
// POST/PATCH/PUT upload session endpoints above.
@['/v2/:username/:repo_name/blobs/:digest'; put]
pub fn (mut app App) oci_put_blob(mut ctx Context, username string, repo_name string,
	digest string) veb.Result {
	repo, identity := app.registry_repo(mut ctx, username, repo_name, true) or { return veb.no_result() }
	if i64(ctx.req.data.len) > app.package_size_limit() {
		return ctx.registry_error(413, 'BLOB_UPLOAD_INVALID', 'upload exceeds the configured size limit')
	}
	if !registry_valid_digest(digest) || digest != 'sha256:${sha256.sum(ctx.req.data.bytes()).hex()}' {
		return ctx.registry_error(400, 'DIGEST_INVALID', 'provided digest does not match the uploaded content')
	}
	blob := app.upload_container_blob_with_access(repo, identity.user_id, identity.access_level,
		ctx.req.data.bytes()) or { return ctx.registry_operation_error(err) }
	return ctx.registry_blob_created(repo, blob)
}

@['/v2/:username/:repo_name/manifests/:reference'; get]
pub fn (mut app App) oci_get_manifest(mut ctx Context, username string, repo_name string,
	reference string) veb.Result {
	repo, _ := app.registry_repo(mut ctx, username, repo_name, false) or { return veb.no_result() }
	if !registry_valid_reference(reference) {
		return ctx.registry_error(400, 'MANIFEST_INVALID', 'invalid manifest reference')
	}
	manifest, data := app.pull_container_manifest(repo.id, repo.name, reference) or {
		return ctx.registry_error(404, 'MANIFEST_UNKNOWN', 'manifest is not present in this repository')
	}
	ctx.set_custom_header('Docker-Content-Digest', manifest.digest) or {}
	return ctx.registry_response(200, manifest.media_type, data.bytestr())
}

@['/v2/:username/:repo_name/manifests/:reference'; head]
pub fn (mut app App) oci_head_manifest(mut ctx Context, username string, repo_name string,
	reference string) veb.Result {
	repo, _ := app.registry_repo(mut ctx, username, repo_name, false) or { return veb.no_result() }
	if !registry_valid_reference(reference) {
		return ctx.registry_error(400, 'MANIFEST_INVALID', 'invalid manifest reference')
	}
	manifest := app.find_container_manifest(repo.id, repo.name, reference) or {
		return ctx.registry_error(404, 'MANIFEST_UNKNOWN', 'manifest is not present in this repository')
	}
	blob := app.find_platform_blob_by_oid(manifest.digest[7..]) or {
		return ctx.registry_error(404, 'MANIFEST_UNKNOWN', 'manifest content is unavailable')
	}
	ctx.set_content_type(manifest.media_type)
	ctx.set_custom_header('Docker-Content-Digest', manifest.digest) or {}
	ctx.set_header(.content_length, blob.size.str())
	ctx.res.set_status(.ok)
	return ctx.ok('')
}

@['/v2/:username/:repo_name/manifests/:reference'; put]
pub fn (mut app App) oci_put_manifest(mut ctx Context, username string, repo_name string,
	reference string) veb.Result {
	repo, identity := app.registry_repo(mut ctx, username, repo_name, true) or { return veb.no_result() }
	if !registry_valid_reference(reference) {
		return ctx.registry_error(400, 'MANIFEST_INVALID', 'invalid manifest reference')
	}
	media_type := ctx.get_header(.content_type) or { '' }
	manifest := app.publish_container_manifest_with_access(repo, identity.user_id, identity.access_level,
		repo.name, reference, media_type, ctx.req.data.bytes()) or { return ctx.registry_operation_error(err) }
	ctx.set_custom_header('Docker-Content-Digest', manifest.digest) or {}
	ctx.set_custom_header('Location', '/v2/${repo.user_name}/${repo.name}/manifests/${manifest.digest}') or {}
	return ctx.registry_response(201, 'application/octet-stream', '')
}

@['/v2/:username/:repo_name/manifests/:reference'; delete]
pub fn (mut app App) oci_delete_manifest(mut ctx Context, username string, repo_name string,
	reference string) veb.Result {
	repo, identity := app.registry_repo(mut ctx, username, repo_name, true) or { return veb.no_result() }
	if !registry_valid_digest(reference) {
		return ctx.registry_error(400, 'DIGEST_INVALID', 'delete a manifest by its sha256 digest')
	}
	app.delete_container_manifest_digest(repo, identity.user_id, identity.access_level,
		repo.name, reference) or { return ctx.registry_operation_error(err) }
	return ctx.registry_response(202, 'application/octet-stream', '')
}

@['/v2/:username/:repo_name/tags/list'; get]
pub fn (mut app App) oci_list_tags(mut ctx Context, username string, repo_name string) veb.Result {
	repo, _ := app.registry_repo(mut ctx, username, repo_name, false) or { return veb.no_result() }
	mut limit := i64(1000)
	if requested_limit := ctx.query['n'] {
		limit = registry_parse_nonnegative(requested_limit) or {
			return ctx.registry_error(400, 'UNSUPPORTED', 'tag page size must be a nonnegative integer')
		}
		if limit > 1000 {
			limit = 1000
		}
	}
	last := ctx.query['last'] or { '' }
	tags := app.list_container_tags(repo.id, repo.name).filter(it > last)
	end := if limit < i64(tags.len) { int(limit) } else { tags.len }
	page := tags[..end]
	if end > 0 && end < tags.len {
		ctx.set_header(.link, '</v2/${repo.user_name}/${repo.name}/tags/list?n=${limit}&last=${urllib.query_escape(page.last())}>; rel="next"')
	}
	return ctx.registry_response(200, 'application/json', json.encode(RegistryTagsResponse{
		name: '${repo.user_name}/${repo.name}'
		tags: page
	}))
}
