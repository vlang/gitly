module main

import net.http
import veb

const repo_logos_dir = 'repo-logos'

@['/:username/:repo_name/-/logo'; get; head]
pub fn (mut app App) repo_logo(mut ctx Context, username string, repo_name string) veb.Result {
	ctx.set_header(.cache_control, 'no-store')
	repo := app.find_repo_by_name_and_username(repo_name, username) or { return ctx.not_found() }
	if repo.logo == '' || !app.can_read_repo(ctx, repo) {
		return ctx.not_found()
	}
	return app.serve_uploaded_image(mut ctx, repo_logos_dir, repo.logo)
}

@['/:username/:repo_name/settings/logo'; post]
pub fn (mut app App) update_repo_logo(mut ctx Context, username string, repo_name string) veb.Result {
	repo := app.find_repo_by_name_and_username(repo_name, username) or { return ctx.not_found() }
	if !app.can_admin_repo(ctx, repo) {
		return ctx.not_found()
	}
	if ctx.form['action'] == 'remove' {
		app.set_repo_logo(repo, '') or {
			app.warn('Could not remove logo for repository ${repo.id}: ${err}')
			ctx.res.set_status(.internal_server_error)
			ctx.error('Could not remove the repository logo')
			return app.repo_settings(mut ctx, username, repo_name)
		}
	} else {
		file := uploaded_image(ctx.files['file']) or {
			ctx.res.set_status(http.status_from_int(err.code()))
			ctx.error(err.msg())
			return app.repo_settings(mut ctx, username, repo_name)
		}
		app.save_repo_logo(repo, file) or {
			app.warn('Could not save logo for repository ${repo.id}: ${err}')
			ctx.res.set_status(.internal_server_error)
			ctx.error('Could not save the repository logo')
			return app.repo_settings(mut ctx, username, repo_name)
		}
	}
	return ctx.redirect('/${username}/${repo_name}/settings#repo-logo', typ: .see_other)
}

fn (mut app App) save_repo_logo(repo Repo, file http.FileData) ! {
	filename := app.store_uploaded_image(repo_logos_dir, repo.id, file)!
	app.set_repo_logo(repo, filename) or {
		app.remove_uploaded_image(repo_logos_dir, filename)
		return err
	}
}

fn (mut app App) set_repo_logo(repo Repo, logo string) ! {
	rows := db_exec_param_values(mut app.db, 'update ${sql_table('Repo')} set logo = ${db_parameter_marker(0)}
		where id = ${db_parameter_marker(1)} and logo = ${db_parameter_marker(2)}
		and user_name = ${db_parameter_marker(3)} and is_deleted is false returning id',
		[logo, repo.id.str(), repo.logo, repo.user_name])!
	if rows.len != 1 {
		return error('repository changed while saving its logo')
	}
	app.remove_uploaded_image(repo_logos_dir, repo.logo)
}
