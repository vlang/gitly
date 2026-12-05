module main

import config
import crypto.sha256
import encoding.base64
import net.http
import os
import time
import veb
import x.json2 as json

fn registry_auth_test_app() !(&App, string) {
	db_path := os.join_path(os.temp_dir(), 'gitly_registry_auth_${os.getpid()}.sqlite')
	os.rm(db_path) or {}
	conf := config.Config{
		repo_storage_path: os.temp_dir()
		archive_path:      os.temp_dir()
		avatars_path:      os.temp_dir()
		sqlite:            config.SqliteConfig{
			path: db_path
		}
	}
	mut app := &App{
		db:                   connect_db(conf)!
		config:               conf
		registry_signing_key: new_registry_signing_key()!
	}
	app.create_tables()!
	for index, name in ['alice', 'bob'] {
		id := index + 1
		salt := 'salt-${id}'
		user := User{
			id:            id
			username:      name
			password:      sha256.sum('${name}-password${salt}'.bytes()).hex()
			salt:          salt
			is_registered: true
		}
		sql app.db {
			insert user into User
		}!
	}
	for id, name in ['public', 'private', 'other'] {
		app.add_repo(Repo{
			id:             id + 1
			name:           name
			user_id:        if id == 2 { 2 } else { 1 }
			user_name:      if id == 2 { 'bob' } else { 'alice' }
			is_public:      id == 0
			primary_branch: 'main'
		})!
	}
	return app, db_path
}

fn cleanup_registry_auth_test_app(mut app App, db_path string) {
	app.db.close() or {}
	for suffix in ['', '-shm', '-wal'] {
		os.rm(db_path + suffix) or {}
	}
}

fn registry_auth_request(authorization string) Context {
	mut req := http.Request{
		method: .get
		url:    '/v2/'
		header: http.new_header()
	}
	req.header.set(.host, 'registry.example.test')
	if authorization != '' {
		req.header.set(.authorization, authorization)
	}
	return Context{
		Context: veb.Context{
			req: req
			res: http.Response{
				header: http.new_header()
			}
		}
	}
}

fn registry_auth_basic(username string, credential string) Context {
	return registry_auth_request('Basic ${base64.encode_str('${username}:${credential}')}')
}

fn registry_auth_issue_token(mut app App, authorization string, scope string) string {
	mut ctx := registry_auth_request(authorization)
	ctx.req.url = '/v2/token'
	ctx.query = {
		'service': 'registry.example.test'
		'scope':   scope
	}
	app.oci_registry_token(mut ctx)
	assert ctx.res.status_code == 200, ctx.res.body
	response := json.decode[RegistryTokenResponse](ctx.res.body) or { panic(err) }
	assert response.expires_in == registry_token_ttl
	assert response.access_token == response.token
	assert (ctx.res.header.get(.cache_control) or { '' }) == 'no-store'
	return response.token
}

fn registry_auth_bearer(token string) Context {
	return registry_auth_request('Bearer ${token}')
}

fn test_registry_anonymous_bearer_tokens_grant_only_current_public_pulls() {
	$if sqlite ? {
		mut app, db_path := registry_auth_test_app()!
		defer { cleanup_registry_auth_test_app(mut app, db_path) }
		public_repo := app.find_repo_by_id(1) or { panic('public repo missing') }
		private_repo := app.find_repo_by_id(2) or { panic('private repo missing') }
		mut request := registry_auth_request('')
		request.req.url = '/v2/token?scope=repository:alice/public:pull,push&scope=repository:alice/private:pull'
		app.oci_registry_token(mut request)
		assert request.res.status_code == 200
		token := (json.decode[RegistryTokenResponse](request.res.body) or { panic(err) }).token
		claims := app.verify_registry_token(token, 'registry.example.test') or { panic('invalid token') }
		assert claims.auth_kind == 'anonymous'
		assert claims.access.len == 1
		assert claims.access[0].actions == ['pull']
		mut ping := registry_auth_bearer(token)
		assert app.registry_login(mut ping)
		mut pull := registry_auth_bearer(token)
		assert app.registry_authenticate(mut pull, public_repo, false) != none
		mut push := registry_auth_bearer(token)
		assert app.registry_authenticate(mut push, public_repo, true) == none
		assert_registry_auth_challenge(push)
		mut private_pull := registry_auth_bearer(token)
		assert app.registry_authenticate(mut private_pull, private_repo, false) == none
		assert_registry_auth_challenge(private_pull)
		is_public := false
		sql app.db { update Repo set is_public = is_public where id == public_repo.id }!
		hidden_repo := app.find_repo_by_id(public_repo.id) or { panic('repo missing') }
		mut hidden_pull := registry_auth_bearer(token)
		assert app.registry_authenticate(mut hidden_pull, hidden_repo, false) == none
		assert_registry_auth_challenge(hidden_pull)
	} $else {
		assert true
	}
}

fn test_registry_bearer_signatures_audience_expiry_and_source_key_are_enforced() {
	$if sqlite ? {
		mut app, db_path := registry_auth_test_app()!
		defer { cleanup_registry_auth_test_app(mut app, db_path) }
		token := registry_auth_issue_token(mut app, '', 'repository:alice/public:pull')
		claims := app.verify_registry_token(token, 'registry.example.test') or { panic('invalid token') }
		assert app.verify_registry_token(token, 'different.example.test') == none
		parts := token.split('.')
		for invalid in ['', 'invalid', '${parts[0]}.${parts[1]}.invalid',
			'${parts[0]}.${parts[1]}a.${parts[2]}', 'none.${parts[1]}.${parts[2]}'] {
			assert app.verify_registry_token(invalid, 'registry.example.test') == none
		}
		now := time.now().unix()
		expired := app.sign_registry_token(RegistryTokenClaims{
			...claims
			iat: now - 600
			exp: now - 300
		})!
		assert app.verify_registry_token(expired, 'registry.example.test') == none
		too_long := app.sign_registry_token(RegistryTokenClaims{
			...claims
			exp: claims.iat + registry_token_ttl + 1
		})!
		assert app.verify_registry_token(too_long, 'registry.example.test') == none
		app.registry_signing_key = new_registry_signing_key()!
		assert app.verify_registry_token(token, 'registry.example.test') == none
		assert registry_signing_key_for_secret('shared-secret')! == registry_signing_key_for_secret('shared-secret')!
		assert registry_signing_key_for_secret('other-secret')! != registry_signing_key_for_secret('shared-secret')!
	} $else {
		assert true
	}
}

fn test_registry_bearer_tokens_recheck_pat_scopes_revocation_and_project_access() {
	$if sqlite ? {
		mut app, db_path := registry_auth_test_app()!
		defer { cleanup_registry_auth_test_app(mut app, db_path) }
		repo := app.find_repo_by_id(2) or { panic('private repo missing') }
		now := int(time.now().unix())
		pat_id, secret := app.add_scoped_api_token(2, 'registry', [api_token_scope_write_repository], now + 3600)!
		member_id := app.add_project_member(repo.id, 2, 'developer')!
		authorization := 'Basic ${base64.encode_str('bob:${secret}')}'
		token := registry_auth_issue_token(mut app, authorization, 'repository:alice/private:pull,push')
		claims := app.verify_registry_token(token, 'registry.example.test') or { panic('invalid token') }
		assert claims.auth_kind == 'pat'
		assert claims.token_id == pat_id
		assert !base64.url_decode_str(token.split('.')[1]).contains(secret)
		mut initial := registry_auth_bearer(token)
		assert app.registry_authenticate(mut initial, repo, true) != none
		app.set_user_block_status(2, true)!
		mut blocked := registry_auth_bearer(token)
		assert app.registry_authenticate(mut blocked, repo, false) == none
		app.set_user_block_status(2, false)!
		app.remove_project_member(repo.id, member_id)!
		mut removed := registry_auth_bearer(token)
		assert app.registry_authenticate(mut removed, repo, false) == none
		app.add_project_member(repo.id, 2, 'developer')!
		read_scope := api_token_scope_read_repository
		sql app.db { update ApiToken set scopes = read_scope where id == pat_id }!
		mut no_write := registry_auth_bearer(token)
		assert app.registry_authenticate(mut no_write, repo, true) == none
		mut still_read := registry_auth_bearer(token)
		assert app.registry_authenticate(mut still_read, repo, false) != none
		expired_at := now - 1
		sql app.db { update ApiToken set expires_at = expired_at where id == pat_id }!
		mut expired := registry_auth_bearer(token)
		assert app.registry_authenticate(mut expired, repo, false) == none
		app.delete_api_token(2, pat_id)!
		mut revoked := registry_auth_bearer(token)
		assert !app.registry_login(mut revoked)
	} $else {
		assert true
	}
}

fn test_registry_bearer_deploy_tokens_stay_bound_to_their_repository_and_revocation() {
	$if sqlite ? {
		mut app, db_path := registry_auth_test_app()!
		defer { cleanup_registry_auth_test_app(mut app, db_path) }
		repo := app.find_repo_by_id(2) or { panic('private repo missing') }
		other := app.find_repo_by_id(3) or { panic('other repo missing') }
		id, username, secret := app.add_deploy_token(repo.id, 1, 'registry',
			[deploy_token_scope_write_repository], int(time.now().unix()) + 3600)!
		authorization := 'Basic ${base64.encode_str('${username}:${secret}')}'
		token := registry_auth_issue_token(mut app, authorization,
			'repository:alice/private:pull,push repository:bob/other:pull,push')
		claims := app.verify_registry_token(token, 'registry.example.test') or { panic('invalid token') }
		assert claims.auth_kind == 'deploy'
		assert claims.token_id == id
		assert claims.access.len == 1
		assert !base64.url_decode_str(token.split('.')[1]).contains(secret)
		mut own := registry_auth_bearer(token)
		assert (app.registry_authenticate(mut own, repo, true) or { GitHttpIdentity{} }).is_deploy_token
		mut cross_repo := registry_auth_bearer(token)
		assert app.registry_authenticate(mut cross_repo, other, false) == none
		app.revoke_deploy_token(repo.id, id)!
		mut revoked := registry_auth_bearer(token)
		assert app.registry_authenticate(mut revoked, repo, false) == none
		assert_registry_auth_challenge(revoked)
	} $else {
		assert true
	}
}

fn test_registry_token_endpoint_rejects_invalid_credentials_and_unsafe_realms() {
	$if sqlite ? {
		mut app, db_path := registry_auth_test_app()!
		defer { cleanup_registry_auth_test_app(mut app, db_path) }
		mut bad_credentials := registry_auth_basic('alice', 'wrong-password')
		bad_credentials.req.url = '/v2/token'
		app.oci_registry_token(mut bad_credentials)
		assert bad_credentials.res.status_code == 401
		assert (bad_credentials.res.header.get(.www_authenticate) or { '' }) == registry_basic_challenge
		mut wrong_service := registry_auth_request('')
		wrong_service.req.url = '/v2/token?service=other.example.test'
		app.oci_registry_token(mut wrong_service)
		assert wrong_service.res.status_code == 400
		for host in ['evil.test/path', 'evil.test@trusted.test', 'evil.test"', 'evil.test:99999',
			'evil.test:', 'evil.test\\path', 'evil.test bad'] {
			mut invalid := registry_auth_request('')
			invalid.req.header.set(.host, host)
			assert !app.registry_login(mut invalid)
			assert invalid.res.status_code == 400
			assert (invalid.res.header.get(.www_authenticate) or { '' }) == ''
		}
		app.config = config.Config{ ...app.config, cookie_secure: true }
		mut secure := registry_auth_request('')
		assert !app.registry_login(mut secure)
		assert (secure.res.header.get(.www_authenticate) or { '' }).starts_with('Bearer realm="https://registry.example.test/v2/token"')
	} $else {
		assert true
	}
}

fn assert_registry_auth_challenge(ctx Context) {
	assert ctx.res.status_code == 401
	assert (ctx.res.header.get(.www_authenticate) or { '' }).starts_with('Bearer realm="http://registry.example.test/v2/token",service="registry.example.test"')
	assert (ctx.res.header.get_custom('Docker-Distribution-Api-Version') or { '' }) == 'registry/2.0'
	assert ctx.res.body.contains('"errors"')
	assert ctx.res.body.contains('UNAUTHORIZED')
}

fn test_registry_ping_requires_and_validates_credentials() {
	$if sqlite ? {
		mut app, db_path := registry_auth_test_app()!
		defer {
			cleanup_registry_auth_test_app(mut app, db_path)
		}
		for authorization in ['', 'Bearer invalid', 'Basic', 'Basic !!!', 'Basic ✓✓✓✓',
			'Basic ${base64.encode_str('alice:wrong-password')}',
			'Basic ${base64.encode_str('missing:alice-password')}',
			'Basic ${base64.encode_str('alice:')}'] {
			mut ctx := registry_auth_request(authorization)
			assert !app.registry_login(mut ctx)
			assert_registry_auth_challenge(ctx)
		}
		mut valid := registry_auth_basic('alice', 'alice-password')
		assert app.registry_login(mut valid)
		assert !valid.done
		mut cookie_only := registry_auth_request('')
		cookie_only.logged_in = true
		cookie_only.user = app.get_user_by_id(1) or { panic('alice missing') }
		assert !app.registry_login(mut cookie_only)
		assert_registry_auth_challenge(cookie_only)
	} $else {
		assert true
	}
}

fn test_registry_public_reads_are_anonymous_but_supplied_credentials_are_checked() {
	$if sqlite ? {
		mut app, db_path := registry_auth_test_app()!
		defer {
			cleanup_registry_auth_test_app(mut app, db_path)
		}
		public_repo := app.find_repo_by_id(1) or { panic('public repo missing') }
		private_repo := app.find_repo_by_id(2) or { panic('private repo missing') }
		mut public_read := registry_auth_request('')
		identity := app.registry_authenticate(mut public_read, public_repo, false) or {
			panic('anonymous public pull rejected')
		}
		assert identity.user_id == 0
		assert identity.access_level == 0
		for repo in [public_repo, private_repo] {
			mut unauthenticated_write := registry_auth_request('')
			assert app.registry_authenticate(mut unauthenticated_write, repo, true) == none
			assert_registry_auth_challenge(unauthenticated_write)
		}
		mut private_read := registry_auth_request('')
		private_read.logged_in = true
		private_read.user = app.get_user_by_id(1) or { panic('alice missing') }
		assert app.registry_authenticate(mut private_read, private_repo, false) == none
		assert_registry_auth_challenge(private_read)
		for authorization in ['Bearer invalid', 'Basic !!!',
			'Basic ${base64.encode_str('alice:wrong-password')}'] {
			mut invalid := registry_auth_request(authorization)
			assert app.registry_authenticate(mut invalid, public_repo, false) == none
			assert_registry_auth_challenge(invalid)
		}
		mut empty_header := registry_auth_request('')
		empty_header.req.header.set(.authorization, '')
		assert app.registry_authenticate(mut empty_header, public_repo, false) == none
		assert_registry_auth_challenge(empty_header)
		mut outsider := registry_auth_basic('bob', 'bob-password')
		assert app.registry_authenticate(mut outsider, private_repo, false) == none
		assert outsider.res.status_code == 404
		assert outsider.res.body.contains('NAME_UNKNOWN')
	} $else {
		assert true
	}
}

fn test_registry_user_tokens_preserve_scopes_expiry_user_binding_and_two_factor() {
	$if sqlite ? {
		mut app, db_path := registry_auth_test_app()!
		defer {
			cleanup_registry_auth_test_app(mut app, db_path)
		}
		repo := app.find_repo_by_id(2) or { panic('private repo missing') }
		expires_at := int(time.now().unix()) + 3600
		read_id, read_token := app.add_scoped_api_token(1, 'pull', [api_token_scope_read_repository],
			expires_at)!
		write_id, write_token := app.add_scoped_api_token(1, 'push', [api_token_scope_write_repository],
			expires_at)!
		_, api_only := app.add_scoped_api_token(1, 'api', [api_token_scope_read_api], expires_at)!
		_, bob_token := app.add_api_token(2, 'bob')!
		mut pull := registry_auth_basic('alice', read_token)
		assert (app.registry_authenticate(mut pull, repo, false) or { GitHttpIdentity{} }).user_id == 1
		mut read_login := registry_auth_basic('alice', read_token)
		assert app.registry_login(mut read_login)
		mut denied_push := registry_auth_basic('alice', read_token)
		assert app.registry_authenticate(mut denied_push, repo, true) == none
		assert_registry_auth_challenge(denied_push)
		mut push := registry_auth_basic('alice', write_token)
		assert (app.registry_authenticate(mut push, repo, true) or { GitHttpIdentity{} }).user_id == 1
		for invalid in [api_only, bob_token] {
			mut ctx := registry_auth_basic('alice', invalid)
			assert !app.registry_login(mut ctx)
			assert_registry_auth_challenge(ctx)
		}
		app.upsert_two_factor(1, 'JBSWY3DPEHPK3PXP', true)!
		mut password := registry_auth_basic('alice', 'alice-password')
		assert !app.registry_login(mut password)
		assert_registry_auth_challenge(password)
		mut pat := registry_auth_basic('alice', write_token)
		assert app.registry_login(mut pat)
		expired_at := int(time.now().unix()) - 1
		sql app.db {
			update ApiToken set expires_at = expired_at where id == read_id
		}!
		mut expired := registry_auth_basic('alice', read_token)
		assert !app.registry_login(mut expired)
		assert_registry_auth_challenge(expired)
		app.set_user_block_status(1, true)!
		mut blocked := registry_auth_basic('alice', write_token)
		assert !app.registry_login(mut blocked)
		assert_registry_auth_challenge(blocked)
		app.set_user_block_status(1, false)!
		app.delete_api_token(1, write_id)!
		mut revoked := registry_auth_basic('alice', write_token)
		assert !app.registry_login(mut revoked)
		assert_registry_auth_challenge(revoked)
	} $else {
		assert true
	}
}

fn test_registry_user_push_requires_project_write_access() {
	$if sqlite ? {
		mut app, db_path := registry_auth_test_app()!
		defer {
			cleanup_registry_auth_test_app(mut app, db_path)
		}
		repo := app.find_repo_by_id(2) or { panic('private repo missing') }
		member_id := app.add_project_member(repo.id, 2, 'reporter')!
		mut pull := registry_auth_basic('bob', 'bob-password')
		assert (app.registry_authenticate(mut pull, repo, false) or { GitHttpIdentity{} }).access_level == project_access_reporter
		mut denied_push := registry_auth_basic('bob', 'bob-password')
		assert app.registry_authenticate(mut denied_push, repo, true) == none
		assert denied_push.res.status_code == 404
		app.update_project_member_role(repo.id, member_id, 'developer')!
		mut push := registry_auth_basic('bob', 'bob-password')
		assert (app.registry_authenticate(mut push, repo, true) or { GitHttpIdentity{} }).access_level == project_access_developer
	} $else {
		assert true
	}
}

fn test_registry_deploy_tokens_are_repository_bound_and_honor_scope_and_lifetime() {
	$if sqlite ? {
		mut app, db_path := registry_auth_test_app()!
		defer {
			cleanup_registry_auth_test_app(mut app, db_path)
		}
		repo := app.find_repo_by_id(2) or { panic('private repo missing') }
		public_repo := app.find_repo_by_id(1) or { panic('public repo missing') }
		other_repo := app.find_repo_by_id(3) or { panic('other repo missing') }
		expires_at := int(time.now().unix()) + 3600
		read_id, read_name, read_secret := app.add_deploy_token(repo.id, 1, 'pull',
			[deploy_token_scope_read_repository], expires_at)!
		write_id, write_name, write_secret := app.add_deploy_token(repo.id, 1, 'push',
			[deploy_token_scope_write_repository], expires_at)!
		_, lfs_name, lfs_secret := app.add_deploy_token(repo.id, 1, 'lfs',
			[deploy_token_scope_read_lfs], expires_at)!
		mut login := registry_auth_basic(read_name, read_secret)
		assert app.registry_login(mut login)
		mut pull := registry_auth_basic(read_name, read_secret)
		identity := app.registry_authenticate(mut pull, repo, false) or {
			panic('deploy pull rejected')
		}
		assert identity.is_deploy_token
		assert identity.access_level == project_access_reporter
		mut denied_push := registry_auth_basic(read_name, read_secret)
		assert app.registry_authenticate(mut denied_push, repo, true) == none
		assert_registry_auth_challenge(denied_push)
		mut push := registry_auth_basic(write_name, write_secret)
		assert (app.registry_authenticate(mut push, repo, true) or { GitHttpIdentity{} }).access_level == project_access_developer
		for destination in [public_repo, other_repo] {
			mut cross_repo := registry_auth_basic(write_name, write_secret)
			assert app.registry_authenticate(mut cross_repo, destination, false) == none
			assert_registry_auth_challenge(cross_repo)
		}
		mut mismatched := registry_auth_basic(write_name, read_secret)
		assert !app.registry_login(mut mismatched)
		assert_registry_auth_challenge(mismatched)
		mut lfs_only := registry_auth_basic(lfs_name, lfs_secret)
		assert !app.registry_login(mut lfs_only)
		assert_registry_auth_challenge(lfs_only)
		expired_at := int(time.now().unix()) - 1
		sql app.db {
			update DeployToken set expires_at = expired_at where id == read_id
		}!
		mut expired := registry_auth_basic(read_name, read_secret)
		assert !app.registry_login(mut expired)
		assert_registry_auth_challenge(expired)
		app.revoke_deploy_token(repo.id, write_id)!
		mut revoked := registry_auth_basic(write_name, write_secret)
		assert !app.registry_login(mut revoked)
		assert_registry_auth_challenge(revoked)
		_, orphan_name, orphan_secret := app.add_deploy_token(repo.id, 1, 'orphan',
			[deploy_token_scope_read_repository], expires_at)!
		deleted := true
		sql app.db {
			update Repo set is_deleted = deleted where id == repo.id
		}!
		mut deleted_repo := registry_auth_basic(orphan_name, orphan_secret)
		assert !app.registry_login(mut deleted_repo)
		assert_registry_auth_challenge(deleted_repo)
	} $else {
		assert true
	}
}
