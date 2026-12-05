module main

import config
import crypto.sha256
import encoding.base64
import net.http
import os
import time
import veb
import x.json2 as json

fn registry_route_fixture(label string) !(&App, string, string) {
	root := os.join_path(os.temp_dir(), 'gitly_registry_routes_${label}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root)!
	conf := config.Config{
		repo_storage_path:      os.join_path(root, 'repos')
		object_storage_path:    os.join_path(root, 'objects')
		max_package_size_bytes: 1024 * 1024
		sqlite:                 config.SqliteConfig{ path: os.join_path(root, 'db.sqlite') }
	}
	mut app := &App{ db: connect_db(conf)!, config: conf }
	app.create_tables()!
	app.migrate_tables()!
	user := User{ id: 1, username: 'owner', is_registered: true }
	sql app.db {
		insert user into User
	}!
	for id, name in ['project', 'other'] {
		app.add_repo(Repo{
			id:        id + 1
			user_id:   1
			user_name: 'owner'
			name:      name
			git_dir:   os.join_path(root, 'repos', name)
			status:    .done
			is_public: true
		})!
	}
	_, plain := app.add_scoped_api_token(1, 'registry writer', [api_token_scope_write_repository],
		int(time.now().unix()) + 3600)!
	return app, root, 'Basic ' + base64.encode_str('owner:${plain}')
}

fn registry_route_cleanup(mut app App, root string) {
	app.db.close() or {}
	os.rmdir_all(root) or {}
}

fn registry_route_request(method http.Method, auth string, data string,
	query map[string]string) Context {
	mut header := http.new_header()
	header.set(.host, 'registry.example.test')
	if auth != '' {
		header.set(.authorization, auth)
	}
	return Context{
		Context: veb.Context{
			req:   http.Request{ method: method, header: header, data: data }
			query: query.clone()
			res:   http.Response{ header: http.new_header() }
		}
	}
}

fn registry_route_error_code(ctx Context) string {
	decoded := json.decode[RegistryErrorEnvelope](ctx.res.body) or { return '' }
	return if decoded.errors.len > 0 { decoded.errors[0].code } else { '' }
}

fn registry_route_put_blob(mut app App, auth string, data string) !string {
	digest := 'sha256:${sha256.sum(data.bytes()).hex()}'
	mut ctx := registry_route_request(.post, auth, data, {
		'digest': digest
	})
	app.oci_start_blob_upload(mut ctx, 'owner', 'project')
	assert ctx.res.status_code == 201, ctx.res.body
	assert ctx.res.header.get_custom('Docker-Content-Digest') or { '' } == digest
	return digest
}

fn registry_route_manifest(config_digest string, config_size int, version string) string {
	return '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json",' +
		'"config":{"mediaType":"application/vnd.oci.image.config.v1+json",' +
		'"digest":"${config_digest}","size":${config_size}},"layers":[],"annotations":{"version":"${version}"}}'
}

fn registry_route_put_manifest(mut app App, auth string, reference string, payload string) Context {
	mut ctx := registry_route_request(.put, auth, payload, {})
	ctx.req.header.set(.content_type, 'application/vnd.oci.image.manifest.v1+json')
	app.oci_put_manifest(mut ctx, 'owner', 'project', reference)
	return ctx
}

fn test_registry_upload_http_contract_and_repository_isolation() {
	$if sqlite ? {
		mut app, root, auth := registry_route_fixture('upload')!
		defer { registry_route_cleanup(mut app, root) }
		mut start := registry_route_request(.post, auth, '', {})
		app.oci_start_blob_upload(mut start, 'owner', 'project')
		assert start.res.status_code == 202
		uuid := start.res.header.get_custom('Docker-Upload-UUID') or { panic('missing upload id') }
		assert start.res.header.get(.location) or { '' } == '/v2/owner/project/blobs/uploads/${uuid}'
		assert start.res.header.get_custom('Range') or { '' } == '0-0'

		mut append := registry_route_request(.patch, auth, 'abc', {})
		append.req.header.set(.content_range, '0-2')
		app.oci_append_blob_upload(mut append, 'owner', 'project', uuid)
		assert append.res.status_code == 202
		assert append.res.header.get_custom('Range') or { '' } == '0-2'

		mut replay := registry_route_request(.patch, auth, 'abc', {})
		replay.req.header.set(.content_range, '0-2')
		app.oci_append_blob_upload(mut replay, 'owner', 'project', uuid)
		assert replay.res.status_code == 416
		assert registry_route_error_code(replay) == 'BLOB_UPLOAD_INVALID'
		assert replay.res.header.get_custom('Range') or { '' } == '0-2'

		mut status := registry_route_request(.get, auth, '', {})
		app.oci_blob_upload_status(mut status, 'owner', 'project', uuid)
		assert status.res.status_code == 204
		assert status.res.header.get_custom('Range') or { '' } == '0-2'
		assert status.res.body == ''

		mut wrong_repo := registry_route_request(.get, auth, '', {})
		app.oci_blob_upload_status(mut wrong_repo, 'owner', 'other', uuid)
		assert wrong_repo.res.status_code == 404
		assert registry_route_error_code(wrong_repo) == 'BLOB_UPLOAD_UNKNOWN'

		mut bad_digest := registry_route_request(.put, auth, '', {
			'digest': 'sha256:${'0'.repeat(64)}'
		})
		app.oci_finish_blob_upload(mut bad_digest, 'owner', 'project', uuid)
		assert bad_digest.res.status_code == 400
		assert registry_route_error_code(bad_digest) == 'DIGEST_INVALID'

		digest := 'sha256:${sha256.sum('abcdef'.bytes()).hex()}'
		mut finish := registry_route_request(.put, auth, 'def', {
			'digest': digest
		})
		finish.req.header.set(.content_range, '3-5')
		app.oci_finish_blob_upload(mut finish, 'owner', 'project', uuid)
		assert finish.res.status_code == 201, finish.res.body
		assert finish.res.header.get(.location) or { '' } == '/v2/owner/project/blobs/${digest}'
		assert finish.res.header.get_custom('Docker-Content-Digest') or { '' } == digest

		mut head := registry_route_request(.head, '', '', {})
		app.oci_head_blob(mut head, 'owner', 'project', digest)
		assert head.res.status_code == 200
		assert head.res.body == ''
		assert head.res.header.get(.content_length) or { '' } == '6'
		assert head.res.header.get_custom('Docker-Distribution-API-Version') or { '' } == 'registry/2.0'

		mut get := registry_route_request(.get, '', '', {})
		app.oci_get_blob(mut get, 'owner', 'project', digest)
		assert get.res.status_code == 200
		assert get.res.body == 'abcdef'

		mut partial := registry_route_request(.get, '', '', {})
		partial.req.header.set(.range, 'bytes=2-4')
		app.oci_get_blob(mut partial, 'owner', 'project', digest)
		assert partial.res.status_code == 206
		assert partial.res.body == 'cde'
		assert partial.res.header.get(.content_range) or { '' } == 'bytes 2-4/6'
		assert partial.res.header.get(.content_length) or { '' } == '3'

		mut unrelated := registry_route_request(.get, '', '', {})
		app.oci_get_blob(mut unrelated, 'owner', 'other', digest)
		assert unrelated.res.status_code == 404
		assert registry_route_error_code(unrelated) == 'BLOB_UNKNOWN'

		mut completed := registry_route_request(.get, auth, '', {})
		app.oci_blob_upload_status(mut completed, 'owner', 'project', uuid)
		assert completed.res.status_code == 404

		mut cancel_start := registry_route_request(.post, auth, '', {})
		app.oci_start_blob_upload(mut cancel_start, 'owner', 'project')
		cancel_id := cancel_start.res.header.get_custom('Docker-Upload-UUID') or { panic('missing upload id') }
		mut cancel := registry_route_request(.delete, auth, '', {})
		app.oci_cancel_blob_upload(mut cancel, 'owner', 'project', cancel_id)
		assert cancel.res.status_code == 204
		mut cancelled := registry_route_request(.get, auth, '', {})
		app.oci_blob_upload_status(mut cancelled, 'owner', 'project', cancel_id)
		assert cancelled.res.status_code == 404
	}
}

fn test_registry_manifest_digest_tags_and_delete_http_contract() {
	$if sqlite ? {
		mut app, root, auth := registry_route_fixture('manifests')!
		defer { registry_route_cleanup(mut app, root) }
		config_data := '{}'
		config_digest := registry_route_put_blob(mut app, auth, config_data)!
		payload := registry_route_manifest(config_digest, config_data.len, 'one')
		published := registry_route_put_manifest(mut app, auth, 'latest', payload)
		assert published.res.status_code == 201, published.res.body
		digest := 'sha256:${sha256.sum(payload.bytes()).hex()}'
		assert published.res.header.get_custom('Docker-Content-Digest') or { '' } == digest
		assert published.res.header.get(.location) or { '' } == '/v2/owner/project/manifests/${digest}'

		mut get := registry_route_request(.get, '', '', {})
		app.oci_get_manifest(mut get, 'owner', 'project', digest)
		assert get.res.status_code == 200, get.res.body
		assert get.res.body == payload
		assert get.res.header.get(.content_length) or { '' } == payload.len.str()
		mut head := registry_route_request(.head, '', '', {})
		app.oci_head_manifest(mut head, 'owner', 'project', digest)
		assert head.res.status_code == 200
		assert head.res.body == ''
		assert head.res.header.get(.content_length) or { '' } == payload.len.str()
		assert head.res.header.get(.content_type) or { '' } == 'application/vnd.oci.image.manifest.v1+json'

		alias := registry_route_put_manifest(mut app, auth, 'v1', payload)
		assert alias.res.status_code == 201
		mut page_one := registry_route_request(.get, '', '', {
			'n': '1'
		})
		app.oci_list_tags(mut page_one, 'owner', 'project')
		tags_one := json.decode[RegistryTagsResponse](page_one.res.body)!
		assert tags_one.name == 'owner/project'
		assert tags_one.tags == ['latest']
		assert page_one.res.header.get(.link) or { '' } == '</v2/owner/project/tags/list?n=1&last=latest>; rel="next"'
		mut page_two := registry_route_request(.get, '', '', {
			'n':    '1'
			'last': 'latest'
		})
		app.oci_list_tags(mut page_two, 'owner', 'project')
		assert json.decode[RegistryTagsResponse](page_two.res.body)!.tags == ['v1']
		assert page_two.res.header.get(.link) or { '' } == ''
		mut no_tags := registry_route_request(.get, '', '', {
			'n': '0'
		})
		app.oci_list_tags(mut no_tags, 'owner', 'project')
		assert json.decode[RegistryTagsResponse](no_tags.res.body)!.tags.len == 0
		mut bad_page := registry_route_request(.get, '', '', {
			'n': '1invalid'
		})
		app.oci_list_tags(mut bad_page, 'owner', 'project')
		assert bad_page.res.status_code == 400

		updated_payload := registry_route_manifest(config_digest, config_data.len, 'two')
		updated := registry_route_put_manifest(mut app, auth, 'latest', updated_payload)
		assert updated.res.status_code == 201
		mut old_digest := registry_route_request(.get, '', '', {})
		app.oci_get_manifest(mut old_digest, 'owner', 'project', digest)
		assert old_digest.res.status_code == 200
		assert old_digest.res.body == payload

		mut remove := registry_route_request(.delete, auth, '', {})
		app.oci_delete_manifest(mut remove, 'owner', 'project', digest)
		assert remove.res.status_code == 202, remove.res.body
		mut missing := registry_route_request(.get, '', '', {})
		app.oci_get_manifest(mut missing, 'owner', 'project', 'v1')
		assert missing.res.status_code == 404
		assert registry_route_error_code(missing) == 'MANIFEST_UNKNOWN'
		mut remaining := registry_route_request(.get, '', '', {})
		app.oci_list_tags(mut remaining, 'owner', 'project')
		assert json.decode[RegistryTagsResponse](remaining.res.body)!.tags == ['latest']
	}
}

fn test_registry_errors_and_range_boundaries() {
	assert registry_valid_digest('sha256:${'a'.repeat(64)}')
	for value in ['', 'sha256:xyz', 'sha512:${'a'.repeat(64)}', 'sha256:${'A'.repeat(64)}'] {
		assert !registry_valid_digest(value)
	}
	for value in ['', '-tag', '.tag', 'tag/name', 'a'.repeat(129)] {
		assert !registry_valid_tag(value)
	}
	assert registry_valid_tag('_test.v1-AMD64')
	assert registry_content_range_matches('3-5', 3, 3)
	assert registry_content_range_matches('bytes 3-5', 3, 3)
	assert !registry_content_range_matches('0-2', 3, 3)
	assert !registry_content_range_matches('3-6', 3, 3)
	assert !registry_content_range_matches('3-9999999999999999999999999', 3, 3)
	assert !registry_content_range_matches('3-5/6', 3, 3)
	assert registry_parse_nonnegative('9223372036854775807') or { -1 } == i64(9223372036854775807)
	assert registry_parse_nonnegative('9223372036854775808') == none
	assert registry_parse_nonnegative('-1') == none
	assert registry_download_range('bytes=9-', 6) == none
	assert registry_download_range('bytes=0-1,3-4', 6) == none
	start, end := registry_download_range('bytes=-3', 6) or { panic('suffix rejected') }
	assert start == 3 && end == 5

	mut ctx := registry_route_request(.head, '', '', {})
	ctx.registry_error(404, 'BLOB_UNKNOWN', 'not found')
	assert ctx.res.body == ''
	assert (ctx.res.header.get(.content_length) or { '0' }).int() > 0
	assert ctx.res.header.get(.content_type) or { '' } == 'application/json'
	assert ctx.res.header.get_custom('Docker-Distribution-API-Version') or { '' } == 'registry/2.0'
}

fn test_registry_dispatch_bypasses_web_form_decoding() {
	$if sqlite ? {
		mut app, root, auth := registry_route_fixture('dispatch')!
		defer { registry_route_cleanup(mut app, root) }
		mut header := http.new_header()
		header.set(.host, 'registry.example.test')
		header.set(.authorization, auth)
		header.set(.content_type, 'application/json')
		// crane sends an empty JSON-labelled upload-start request. This must
		// exercise the actual dispatcher, since invoking a route directly skips
		// veb's automatic form parsing.
		start := veb.render_request[App, Context](mut app, http.Request{
			method: .post
			url:    '/v2/owner/project/blobs/uploads/'
			header: header
		})!
		assert start.res.status_code == 202, start.res.body
		location := start.res.header.get(.location) or { panic('missing upload location') }
		data := '\x00opaque[not-json\xff'
		chunk := veb.render_request[App, Context](mut app, http.Request{
			method: .patch
			url:    location
			header: header
			data:   data
		})!
		assert chunk.res.status_code == 202, chunk.res.body
		digest := 'sha256:${sha256.sum(data.bytes()).hex()}'
		finish := veb.render_request[App, Context](mut app, http.Request{
			method: .put
			url:    '${location}?digest=${digest}'
			header: header
		})!
		assert finish.res.status_code == 201, finish.res.body
		get := veb.render_request[App, Context](mut app, http.Request{
			method: .get
			url:    '/v2/owner/project/blobs/${digest}'
			header: header
		})!
		assert get.res.status_code == 200, get.res.body
		assert get.res.body == data
	}
}
