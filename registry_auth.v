// Copyright (c) 2019-2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import time
import encoding.base64

const registry_basic_challenge = 'Basic realm="Gitly Container Registry"'

fn (mut ctx Context) registry_authentication_required() {
	ctx.set_header(.www_authenticate, registry_basic_challenge)
	ctx.registry_error(401, 'UNAUTHORIZED', 'authentication required')
}

fn (ctx &Context) registry_basic_credentials() ?(string, string) {
	if !ctx.check_basic_authorization_header() {
		return none
	}
	encoded := (ctx.get_header(.authorization) or { return none }).fields()[1]
	// The standard decoder assumes valid ASCII input. Bound and validate the
	// wire representation before decoding an untrusted Authorization header.
	if encoded.len == 0 || encoded.len > ((max_username_len + max_password_len + 3) / 3) * 4
		|| encoded.len % 4 != 0 {
		return none
	}
	content := encoded.trim_right('=')
	if encoded.len - content.len > 2 {
		return none
	}
	for ch in content.bytes() {
		if !ch.is_alnum() && ch !in [`+`, `/`] {
			return none
		}
	}
	if base64.encode_str(base64.decode_str(encoded)) != encoded {
		return none
	}
	username, credential := ctx.extract_user_credentials() or { return none }
	if username == '' || username.len > max_username_len || credential == ''
		|| credential.len > max_password_len {
		return none
	}
	return username, credential
}

// Docker discovers the authentication scheme at /v2/ before sending credentials
// to repository endpoints. Challenge anonymous pings, then validate the supplied
// credentials instead of reporting a successful login unconditionally.
fn (mut app App) registry_login(mut ctx Context) bool {
	ctx.registry_headers()
	header := (ctx.get_header(.authorization) or { '' }).fields()
	if header.len == 2 && header[0].to_lower() == 'bearer' {
		host := registry_request_host(ctx) or {
			app.registry_token_challenge(mut ctx, '', false)
			return false
		}
		claims := app.verify_registry_token(header[1], host) or {
			app.registry_token_challenge(mut ctx, '', false)
			return false
		}
		if app.registry_principal_active(claims) {
			return true
		}
		app.registry_token_challenge(mut ctx, '', false)
		return false
	}
	username, credential := ctx.registry_basic_credentials() or {
		app.registry_token_challenge(mut ctx, '', false)
		return false
	}
	if credential.starts_with('gldt_') {
		// The login URL has no repository name. Resolve only an exact credential
		// match, then apply the normal repository-bound deploy-token policy.
		hashed := hash_api_token(credential)
		tokens := sql app.db {
			select from DeployToken where username == username && token_hash == hashed limit 1
		} or { []DeployToken{} }
		if tokens.len == 1 {
			token := tokens.first()
			if _ := app.find_repo_by_id(token.repo_id) {
				if _ := app.authenticate_deploy_token(token.repo_id, username, credential,
					deploy_token_scope_read_repository, ctx.ip()) {
					return true
				}
			}
		}
	} else if _ := app.user_from_basic_credentials(ctx, false) {
		return true
	}
	app.registry_token_challenge(mut ctx, '', false)
	return false
}

// Registry authorization shares Git's user/PAT/deploy-token policy, but returns
// Distribution JSON errors. Cookies never grant registry access. A public pull
// may be anonymous only when the client did not supply Authorization at all.
fn (mut app App) registry_authenticate(mut ctx Context, repo Repo,
	require_write bool) ?GitHttpIdentity {
	ctx.registry_headers()
	name := '${repo.user_name}/${repo.name}'
	authorization := ctx.get_header(.authorization) or {
		if !require_write && repo.is_public {
			return GitHttpIdentity{}
		}
		app.registry_token_challenge(mut ctx, name, require_write)
		return none
	}
	header := authorization.fields()
	if header.len == 2 && header[0].to_lower() == 'bearer' {
		identity := app.registry_bearer_identity(ctx, repo, require_write) or {
			app.registry_token_challenge(mut ctx, name, require_write)
			return none
		}
		return identity
	}
	username, credential := ctx.registry_basic_credentials() or {
		app.registry_token_challenge(mut ctx, name, require_write)
		return none
	}
	if credential.starts_with('gldt_') {
		required_scope := if require_write {
			deploy_token_scope_write_repository
		} else {
			deploy_token_scope_read_repository
		}
		token := app.authenticate_deploy_token(repo.id, username, credential, required_scope,
			ctx.ip()) or {
			app.registry_token_challenge(mut ctx, name, require_write)
			return none
		}
		return GitHttpIdentity{
			access_level:    if token.allows_scope(deploy_token_scope_write_repository,
				int(time.now().unix())) {
				project_access_developer
			} else {
				project_access_reporter
			}
			is_deploy_token: true
		}
	}
	user := app.user_from_basic_credentials(ctx, require_write) or {
		app.registry_token_challenge(mut ctx, name, require_write)
		return none
	}
	allowed := if require_write {
		app.user_can_write_repo(user.id, repo)
	} else {
		app.user_has_repo_read_access(user.id, repo)
	}
	if !allowed {
		// Match Gitly's Git transport: do not disclose a private repository to a
		// valid account which has no access to it.
		ctx.registry_error(404, 'NAME_UNKNOWN', 'repository not found')
		return none
	}
	return GitHttpIdentity{
		user_id:      user.id
		access_level: app.repo_access_level(user.id, repo)
	}
}
