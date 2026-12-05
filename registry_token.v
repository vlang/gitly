// Copyright (c) 2019-2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import crypto.hmac
import crypto.rand as crypto_rand
import crypto.sha256
import encoding.base64
import net.urllib
import time
import veb
import x.json2 as json

const registry_token_ttl = 300
const registry_jwt_header = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9'

struct RegistryTokenGrant {
	type_   string @[json: 'type']
	name    string
	repo_id int
	actions []string
}

struct RegistryTokenClaims {
	iss       string
	aud       string
	iat       i64
	exp       i64
	auth_kind string
	user_id   int
	token_id  int
	access    []RegistryTokenGrant
}

struct RegistryTokenResponse {
	token        string
	access_token string
	expires_in   int
	issued_at    string
}

fn new_registry_signing_key() ![]u8 {
	return crypto_rand.bytes(32)
}

fn registry_signing_key_for_secret(secret string) ![]u8 {
	if secret == '' {
		return new_registry_signing_key()
	}
	return hmac.new(secret.bytes(), 'gitly-container-registry-bearer-v1'.bytes(),
		sha256.sum, sha256.block_size)
}

// Never construct a credential-bearing URL from forwarding headers. The realm
// stays on the requested host, with the deployment's configured HTTPS policy.
fn registry_request_host(ctx &Context) ?string {
	host := (ctx.get_header(.host) or { return none }).to_lower()
	if host == '' || host.len > 300 {
		return none
	}
	for ch in host.bytes() {
		if !ch.is_alnum() && ch !in [`-`, `.`, `:`, `[`, `]`] {
			return none
		}
	}
	url := urllib.parse('http://${host}') or { return none }
	if url.host != host || url.hostname() == '' || url.path != '' {
		return none
	}
	if port := registry_parse_nonnegative(url.port()) {
		if port < 1 || port > 65535 {
			return none
		}
	} else if url.port() != '' || host.ends_with(':') {
		return none
	}
	return host
}

fn (mut app App) registry_token_challenge(mut ctx Context, name string, require_write bool) {
	host := registry_request_host(ctx) or {
		ctx.registry_error(400, 'NAME_INVALID', 'invalid registry host')
		return
	}
	scheme := if app.config.cookie_secure { 'https' } else { 'http' }
	mut challenge := 'Bearer realm="${scheme}://${host}/v2/token",service="${host}"'
	if name != '' {
		actions := if require_write { 'pull,push' } else { 'pull' }
		challenge += ',scope="repository:${name}:${actions}"'
	}
	ctx.set_header(.www_authenticate, challenge)
	ctx.registry_error(401, 'UNAUTHORIZED', 'authentication required')
}

fn registry_base64url_valid(value string) bool {
	if value == '' || value.len % 4 == 1 {
		return false
	}
	for ch in value.bytes() {
		if !ch.is_alnum() && ch !in [`-`, `_`] {
			return false
		}
	}
	return true
}

fn (app &App) sign_registry_token(claims RegistryTokenClaims) !string {
	if app.registry_signing_key.len < 32 {
		return error('registry signing key is not initialized')
	}
	payload := '${registry_jwt_header}.${base64.url_encode_str(json.encode(claims))}'
	mac := hmac.new(app.registry_signing_key, payload.bytes(), sha256.sum, sha256.block_size)
	return '${payload}.${base64.url_encode(mac)}'
}

fn (app &App) verify_registry_token(token string, audience string) ?RegistryTokenClaims {
	if token.len > 16384 || app.registry_signing_key.len < 32 {
		return none
	}
	parts := token.split('.')
	if parts.len != 3 || parts[0] != registry_jwt_header || !registry_base64url_valid(parts[1])
		|| parts[2].len != 43 || !registry_base64url_valid(parts[2]) {
		return none
	}
	expected := hmac.new(app.registry_signing_key, '${parts[0]}.${parts[1]}'.bytes(),
		sha256.sum, sha256.block_size)
	if !hmac.equal(expected, base64.url_decode(parts[2])) {
		return none
	}
	claims := json.decode[RegistryTokenClaims](base64.url_decode_str(parts[1])) or { return none }
	now := time.now().unix()
	if claims.iss != 'gitly-registry' || claims.aud != audience || claims.iat <= 0
		|| claims.iat > now + 30 || claims.exp <= now || claims.exp <= claims.iat
		|| claims.exp > claims.iat + registry_token_ttl || claims.access.len > 32 {
		return none
	}
	return claims
}

// A bearer credential carries IDs and granted actions, never passwords, PATs,
// deploy secrets, or their stored hashes. Check the current source credential
// and repository permissions on every request so revocations take effect now.
fn (mut app App) registry_principal_active(claims RegistryTokenClaims) bool {
	if claims.auth_kind == 'anonymous' {
		return claims.user_id == 0 && claims.token_id == 0
	}
	if claims.auth_kind == 'deploy' {
		tokens := sql app.db {
			select from DeployToken where id == claims.token_id limit 1
		} or { []DeployToken{} }
		if tokens.len != 1 || claims.user_id != 0
			|| !tokens[0].allows_scope(deploy_token_scope_read_repository, int(time.now().unix())) {
			return false
		}
		return app.find_repo_by_id(tokens[0].repo_id) != none
	}
	user := app.get_user_by_id(claims.user_id) or { return false }
	if !user.is_registered || user.is_blocked {
		return false
	}
	if claims.auth_kind == 'password' {
		return claims.token_id == 0 && !app.user_has_two_factor(user.id)
	}
	if claims.auth_kind == 'pat' {
		tokens := sql app.db {
			select from ApiToken where id == claims.token_id && user_id == claims.user_id limit 1
		} or { []ApiToken{} }
		return tokens.len == 1
			&& tokens[0].allows_scope(api_token_scope_read_repository, int(time.now().unix()))
	}
	return false
}

fn (mut app App) registry_principal_access(claims RegistryTokenClaims, repo Repo,
	require_write bool) ?GitHttpIdentity {
	if !app.registry_principal_active(claims) {
		return none
	}
	if claims.auth_kind == 'anonymous' {
		if !require_write && repo.is_public {
			return GitHttpIdentity{}
		}
		return none
	}
	if claims.auth_kind == 'deploy' {
		tokens := sql app.db {
			select from DeployToken where id == claims.token_id && repo_id == repo.id limit 1
		} or { []DeployToken{} }
		required_scope := if require_write {
			deploy_token_scope_write_repository
		} else {
			deploy_token_scope_read_repository
		}
		if tokens.len != 1 || !tokens[0].allows_scope(required_scope, int(time.now().unix())) {
			return none
		}
		return GitHttpIdentity{
			is_deploy_token: true
			access_level:    if tokens[0].allows_scope(deploy_token_scope_write_repository,
				int(time.now().unix())) {
				project_access_developer
			} else {
				project_access_reporter
			}
		}
	}
	if require_write && claims.auth_kind == 'pat' {
		tokens := sql app.db {
			select from ApiToken where id == claims.token_id && user_id == claims.user_id limit 1
		} or { []ApiToken{} }
		if tokens.len != 1 || !tokens[0].allows_scope(api_token_scope_write_repository,
			int(time.now().unix())) {
			return none
		}
	}
	allowed := if require_write {
		app.user_can_write_repo(claims.user_id, repo)
	} else {
		app.user_has_repo_read_access(claims.user_id, repo)
	}
	if !allowed {
		return none
	}
	return GitHttpIdentity{
		user_id:      claims.user_id
		access_level: app.repo_access_level(claims.user_id, repo)
	}
}

fn (mut app App) registry_bearer_identity(ctx &Context, repo Repo,
	require_write bool) ?GitHttpIdentity {
	header := (ctx.get_header(.authorization) or { return none }).fields()
	if header.len != 2 || header[0].to_lower() != 'bearer' {
		return none
	}
	host := registry_request_host(ctx) or { return none }
	claims := app.verify_registry_token(header[1], host) or { return none }
	name := '${repo.user_name}/${repo.name}'
	action := if require_write { 'push' } else { 'pull' }
	for grant in claims.access {
		if grant.type_ == 'repository' && grant.repo_id == repo.id && grant.name == name
			&& action in grant.actions {
			return app.registry_principal_access(claims, repo, require_write)
		}
	}
	return none
}

fn (mut app App) registry_token_principal(ctx &Context) ?RegistryTokenClaims {
	_ := ctx.get_header(.authorization) or {
		return RegistryTokenClaims{ auth_kind: 'anonymous' }
	}
	username, credential := ctx.registry_basic_credentials() or { return none }
	if credential.starts_with('gldt_') {
		hashed := hash_api_token(credential)
		tokens := sql app.db {
			select from DeployToken where username == username && token_hash == hashed limit 1
		} or { []DeployToken{} }
		if tokens.len != 1 {
			return none
		}
		token := tokens.first()
		app.find_repo_by_id(token.repo_id) or { return none }
		app.authenticate_deploy_token(token.repo_id, username, credential,
			deploy_token_scope_read_repository, ctx.ip()) or { return none }
		return RegistryTokenClaims{ auth_kind: 'deploy', token_id: token.id }
	}
	user := app.user_from_basic_credentials(ctx, false) or { return none }
	if credential.starts_with('glt_') {
		token := app.find_valid_api_token(credential, user.id, api_token_scope_read_repository) or {
			return none
		}
		return RegistryTokenClaims{ auth_kind: 'pat', user_id: user.id, token_id: token.id }
	}
	return RegistryTokenClaims{ auth_kind: 'password', user_id: user.id }
}

@['/v2/token'; get]
pub fn (mut app App) oci_registry_token(mut ctx Context) veb.Result {
	host := registry_request_host(ctx) or {
		return ctx.registry_error(400, 'NAME_INVALID', 'invalid registry host')
	}
	url := urllib.parse(ctx.req.url) or {
		return ctx.registry_error(400, 'UNSUPPORTED', 'invalid token request')
	}
	parameters := url.query()
	service := ctx.query['service'] or { parameters.get('service') or { host } }
	if service != host {
		return ctx.registry_error(400, 'UNSUPPORTED', 'invalid registry service')
	}
	principal := app.registry_token_principal(ctx) or {
		ctx.registry_authentication_required()
		return veb.no_result()
	}
	mut scopes := []string{}
	for value in parameters.get_all('scope') {
		scopes << value.fields()
	}
	if scopes.len == 0 {
		if scope := ctx.query['scope'] {
			scopes << scope.fields()
		}
	}
	if scopes.len > 16 {
		return ctx.registry_error(400, 'UNSUPPORTED', 'too many registry scopes')
	}
	mut grants := []RegistryTokenGrant{}
	for scope in scopes {
		parts := scope.split(':')
		if parts.len != 3 || parts[0] != 'repository' {
			return ctx.registry_error(400, 'UNSUPPORTED', 'unsupported registry scope')
		}
		name := parts[1].split('/')
		if name.len != 2 || parts[1].len > 255 || !registry_valid_repo_component(name[0])
			|| !registry_valid_repo_component(name[1]) {
			return ctx.registry_error(400, 'NAME_INVALID', 'invalid registry scope name')
		}
		repo := app.find_repo_by_name_and_username(name[1], name[0]) or { continue }
		mut actions := []string{}
		for action in ['pull', 'push'] {
			if action in parts[2].split(',') {
				if _ := app.registry_principal_access(principal, repo, action == 'push') {
					actions << action
				}
			}
		}
		if actions.len > 0 {
			grants << RegistryTokenGrant{
				type_:   'repository'
				name:    parts[1]
				repo_id: repo.id
				actions: actions
			}
		}
	}
	now := time.now().unix()
	claims := RegistryTokenClaims{
		...principal
		iss:    'gitly-registry'
		aud:    host
		iat:    now
		exp:    now + registry_token_ttl
		access: grants
	}
	token := app.sign_registry_token(claims) or {
		return ctx.registry_error(500, 'UNKNOWN', 'registry authentication is unavailable')
	}
	ctx.set_header(.cache_control, 'no-store')
	ctx.set_header(.pragma, 'no-cache')
	return ctx.registry_response(200, 'application/json', json.encode(RegistryTokenResponse{
		token:        token
		access_token: token
		expires_in:   registry_token_ttl
		issued_at:    time.unix(now).format_rfc3339()
	}))
}
