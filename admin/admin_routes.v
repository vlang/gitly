module main

import veb

const admin_rows_per_page = 30

@['/admin']
pub fn (mut app App) admin_dashboard(mut ctx Context) veb.Result {
	return app.render_admin_dashboard(mut ctx, '')
}

fn (mut app App) render_admin_dashboard(mut ctx Context, notice string) veb.Result {
	if !ctx.is_admin() {
		return ctx.redirect_to_index()
	}
	admin_page := 'dashboard'
	ssh_configured := app.config.ssh_enabled && app.config.ssh_authorized_keys_path.trim_space() != ''
	return $veb.html('templates/admin/dashboard.html')
}

@['/admin/maintenance/:operation'; post]
pub fn (mut app App) handle_admin_maintenance(mut ctx Context, operation string) veb.Result {
	if !ctx.is_admin() {
		return ctx.redirect_to_index()
	}
	match operation {
		'repository-health' {
			job_id := app.enqueue_platform_job('maintenance', 'repository_health', '', 0, 0, 1) or {
				app.warn('Could not queue repository health check: ${err}')
				ctx.error('Could not queue the repository health check.')
				return app.render_admin_dashboard(mut ctx, '')
			}
			app.record_audit_event('instance', 0, ctx.user.id, 'maintenance.repository_health',
				'job', job_id.str(), '', ctx.ip())
			return ctx.redirect('/admin/platform#job-${job_id}')
		}
		'ssh-keys' {
			if !app.config.ssh_enabled || app.config.ssh_authorized_keys_path.trim_space() == '' {
				ctx.error('Managed SSH keys are disabled.')
				return app.render_admin_dashboard(mut ctx, '')
			}
			app.sync_authorized_keys() or {
				app.warn('Could not synchronize authorized keys: ${err}')
				ctx.error('Could not synchronize managed SSH keys.')
				return app.render_admin_dashboard(mut ctx, '')
			}
			app.record_audit_event('instance', 0, ctx.user.id, 'maintenance.ssh_keys',
				'', '', '', ctx.ip())
			return app.render_admin_dashboard(mut ctx, 'Managed SSH keys synchronized.')
		}
		else {
			return ctx.not_found()
		}
	}
}

@['/admin/settings']
pub fn (mut app App) admin_settings(mut ctx Context) veb.Result {
	if !ctx.is_admin() {
		return ctx.redirect_to_index()
	}

	admin_page := 'settings'
	return $veb.html('templates/admin/settings.html')
}

@['/admin/settings'; post]
pub fn (mut app App) handle_admin_update_settings(mut ctx Context, oauth_client_id string, oauth_client_secret string) veb.Result {
	if !ctx.is_admin() {
		return ctx.redirect_to_index()
	}
	if oauth_client_id.len > 256 || oauth_client_secret.len > max_webhook_secret_len {
		ctx.error('OAuth credentials are too long')
		return app.admin_settings(mut ctx)
	}

	tree_folder_size_enabled := 'tree_folder_size_enabled' in ctx.form
	app.update_gitly_settings(oauth_client_id, oauth_client_secret, tree_folder_size_enabled) or {
		app.info(err.str())
		ctx.error('Could not save settings.')
		return app.admin_settings(mut ctx)
	}

	return ctx.redirect('/admin/settings')
}

@['/admin/users/:user'; post]
pub fn (mut app App) handle_admin_edit_user(mut ctx Context, user_id string) veb.Result {
	if !ctx.is_admin() {
		return ctx.redirect_to_index()
	}

	clear_session := 'stop-session' in ctx.form
	is_blocked := 'is-blocked' in ctx.form
	is_admin := 'is-admin' in ctx.form
	target_id := user_id.int()
	app.get_user_by_id(target_id) or { return ctx.not_found() }

	app.edit_user(target_id, clear_session, is_blocked, is_admin) or {
		ctx.error(err.msg())
		return app.admin_users(mut ctx, '0')
	}

	return ctx.redirect('/admin/users')
}

@['/admin/users']
pub fn (mut app App) admin_users_default(mut ctx Context) veb.Result {
	return app.admin_users(mut ctx, '0')
}

@['/admin/users/:page']
pub fn (mut app App) admin_users(mut ctx Context, page string) veb.Result {
	if !ctx.is_admin() {
		return ctx.redirect_to_index()
	}

	admin_page := 'users'
	user_count := app.get_all_registered_user_count()
	page_count := calculate_pages(user_count, admin_rows_per_page)
	page_i := normalize_page(page, page_count)
	offset := admin_rows_per_page * page_i
	users := app.get_all_registered_users_as_page(offset)
	is_first_page := check_first_page(page_i)
	is_last_page := check_last_page(user_count, offset, admin_rows_per_page)
	prev_page, next_page := generate_prev_next_pages(page_i)

	return $veb.html('templates/admin/users.html')
}

@['/admin/inventory/:kind']
pub fn (mut app App) admin_inventory(mut ctx Context, kind string) veb.Result {
	if !ctx.is_admin() {
		return ctx.redirect_to_index()
	}
	if kind !in ['repositories', 'organizations'] {
		return ctx.not_found()
	}
	admin_page := kind
	is_repositories := kind == 'repositories'
	title := if is_repositories { 'Repositories' } else { 'Organizations' }
	count := if is_repositories {
		sql app.db {
			select count from Repo where is_deleted == false
		} or { return ctx.server_error('Could not count repositories.') }
	} else {
		sql app.db {
			select count from Org
		} or { return ctx.server_error('Could not count organizations.') }
	}
	page_count := calculate_pages(count, admin_rows_per_page)
	page_i := normalize_page(ctx.query['page'] or { '0' }, page_count)
	offset := admin_rows_per_page * page_i
	prev_page, next_page := generate_prev_next_pages(page_i)
	repos := if is_repositories {
		sql app.db {
			select from Repo where is_deleted == false order by id desc limit admin_rows_per_page offset offset
		} or { return ctx.server_error('Could not load repositories.') }
	} else {
		[]Repo{}
	}
	orgs := if is_repositories {
		[]Org{}
	} else {
		sql app.db {
			select from Org order by id desc limit admin_rows_per_page offset offset
		} or { return ctx.server_error('Could not load organizations.') }
	}
	return $veb.html('templates/admin/inventory.html')
}

@['/admin/statistics']
pub fn (mut app App) admin_statistics(mut ctx Context) veb.Result {
	if !ctx.is_admin() {
		return ctx.redirect_to_index()
	}
	admin_page := 'statistics'
	stats := app.get_admin_stats(admin_stats_days)
	return $veb.html('templates/admin/statistics.html')
}
