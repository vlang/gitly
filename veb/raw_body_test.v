module veb

import net.http

struct RegistryRawBodyApp {}

fn (app &RegistryRawBodyApp) skip_form_parsing(req http.Request) bool {
	return req.url.all_before('?').starts_with('/v2/')
}

struct OrdinaryFormApp {}

fn test_raw_protocol_bodies_bypass_form_parser_without_changing_bytes() {
	app := RegistryRawBodyApp{}
	for data in ['', 'not-json\x00\xff', '[]'] {
		req := http.Request{
			method: .post
			url:    '/v2/owner/project/blobs/uploads/?digest=sha256:example'
			header: http.new_header(key: .content_type, value: 'application/json')
			data:   data
		}
		form, files := parse_form_for_app(app, req)!
		assert form.len == 0
		assert files.len == 0
		assert req.data == data
		assert req.header.get(.content_type) or { '' } == 'application/json'
	}
}

fn test_raw_body_hook_preserves_normal_form_parsing() {
	app := RegistryRawBodyApp{}
	ordinary := OrdinaryFormApp{}
	req := http.Request{
		method: .post
		url:    '/api/v1/example'
		header: http.new_header(key: .content_type, value: 'application/json')
		data:   '{"name":"example"}'
	}
	form, _ := parse_form_for_app(app, req)!
	assert form['name'] == 'example'
	ordinary_form, _ := parse_form_for_app(ordinary, req)!
	assert ordinary_form['name'] == 'example'
	mut rejected := false
	parse_form_for_app(app, http.Request{ ...req, data: '' }) or { rejected = true }
	assert rejected
}
