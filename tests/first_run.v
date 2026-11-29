import os
import log
import encoding.html
import net.http
import net.urllib
import time
import json2
import api

const default_branch = 'main'

const test_username = 'bob'

const test_github_repo_url = 'https://github.com/vlang/pcre'

const test_github_repo_primary_branch = 'master'

fn main() {
	mut gitly_process := before()!
	defer {
		after(mut gitly_process)
	}

	test_index_page()
	test_register_page()

	ilog('Register the first user `${test_username}`')
	mut register_headers, token := register_user(test_username, '1234zxcv', 'bob@example.com') or {
		exit_with_message(err.str())
	}

	ilog('Check all cookies that must be present')
	assert register_headers.contains(.set_cookie)

	ilog('Ensure the login token is present after registration')
	has_token := token != ''
	assert has_token

	test_pricing_visibility()
	test_user_page(test_username)
	test_login_with_token(test_username, token)
	test_static_served()
	test_oauth_page()

	description := 'Пример "Gitly" & <V>'
	test_create_repo(token, 'test1', '', description)
	test_admin_panel(token)!
	test_repo_link_preview(test_username, 'test1', description)!
	assert get_repo_commit_count(token, test_username, 'test1', default_branch) == 0
	assert get_repo_issue_count(token, test_username, 'test1') == 0
	assert get_repo_branch_count(token, test_username, 'test1') == 0
	test_image_settings(token, test_username, 'test1')!
	if !external_fixture_available() {
		ilog('Public clone fixture is unavailable in this network; local first-run checks passed.')
		return
	}

	repo_name := 'test2'
	test_create_repo(token, repo_name, test_github_repo_url, 'test description')
	assert wait_for_repo_commits(token, test_username, repo_name, test_github_repo_primary_branch)
	assert get_repo_issue_count(token, test_username, repo_name) == 0
	assert get_repo_branch_count(token, test_username, repo_name) > 0
	test_repo_page(test_username, repo_name)
	test_branch_page(test_username, repo_name, test_github_repo_primary_branch)
	test_repos_page(test_username)
	test_repo_settings_page(test_username, repo_name)
	test_contributors_page(test_username, repo_name)
	// test_issues_page(test_username)
	test_stars_page(test_username)
	test_settings_page(test_username)
	test_commits_page(test_username, repo_name, test_github_repo_primary_branch)
	test_branches_page(test_username, repo_name)
	test_repo_tree(test_username, repo_name, test_github_repo_primary_branch, 'c')
	// this makes sure that the blob (and the tree?) is ready
	test_repo_tree(test_username, repo_name, test_github_repo_primary_branch, 'examples')
	test_blob_page(test_username, repo_name, test_github_repo_primary_branch, 'examples/hello.v')
	// test_refs_page(test_username, repo_name)
	// test_api_branches_count(test_username, repo_name)
	ilog('all tests passed!')
}

fn first_run_root() string {
	return os.join_path(os.temp_dir(), 'gitly_first_run_${os.getpid()}')
}

fn first_run_port() int {
	return 20_000 + os.getpid() % 20_000
}

fn external_fixture_available() bool {
	result := os.exec(['git', 'ls-remote', '--exit-code', test_github_repo_url])
	return result.exit_code == 0
}

fn before() !&os.Process {
	cd_repository_root()!
	test_root := first_run_root()
	if os.exists(test_root) {
		os.rmdir_all(test_root)!
	}
	os.mkdir_all(test_root)!
	os.setenv('GITLY_SQLITE_PATH', os.join_path(test_root, 'gitly.sqlite'), true)
	os.setenv('GITLY_REPO_STORAGE_PATH', os.join_path(test_root, 'repos'), true)
	os.setenv('GITLY_ARCHIVE_PATH', os.join_path(test_root, 'archives'), true)
	os.setenv('GITLY_AVATARS_PATH', os.join_path(test_root, 'avatars'), true)
	os.mkdir_all(os.join_path(test_root, 'avatars'))!
	os.cp('static/assets/default_avatar.png', os.join_path(test_root, 'avatars', 'legacy.png'))!
	os.setenv('GITLY_PORT', first_run_port().str(), true)
	// Some CI/network sandboxes resolve public hosts through an internal proxy.
	// Explicitly trust the one fixture host while keeping the production default
	// fail-closed for private/link-local destinations.
	os.setenv('GITLY_MIRROR_ALLOWED_HOSTS', 'github.com', true)

	binary := os.join_path(test_root, 'gitly-first-run')
	compile_gitly(binary) or {
		cleanup_first_run_files()
		return err
	}
	ilog('Start an isolated Gitly process and wait until it responds')
	mut process := os.new_process(binary)
	process.run()
	wait_gitly(mut process) or {
		stop_gitly(mut process)
		cleanup_first_run_files()
		return err
	}
	return process
}

fn after(mut process os.Process) {
	stop_gitly(mut process)
	cleanup_first_run_files()
}

fn stop_gitly(mut process os.Process) {
	if process.is_alive() {
		process.signal_term()
		for _ in 0 .. 20 {
			if !process.is_alive() {
				break
			}
			time.sleep(50 * time.millisecond)
		}
		if process.is_alive() {
			process.signal_kill()
		}
	}
	process.wait()
	process.close()
}

fn cleanup_first_run_files() {
	for name in ['GITLY_SQLITE_PATH', 'GITLY_REPO_STORAGE_PATH', 'GITLY_ARCHIVE_PATH',
		'GITLY_AVATARS_PATH', 'GITLY_PORT', 'GITLY_MIRROR_ALLOWED_HOSTS'] {
		os.unsetenv(name)
	}
	os.rmdir_all(first_run_root()) or {}
}

@[noreturn]
fn exit_with_message(message string) {
	println(message)
	exit(1)
}

fn ilog(message string) {
	log.info(message)
}

fn cd_repository_root() ! {
	repository_root := os.real_path(os.join_path(os.dir(@FILE), '..'))
	os.chdir(repository_root)!

	ilog('Testing first gitly run.')
}

fn compile_gitly(binary string) ! {
	ilog('Compile gitly')
	mut process := os.new_process(@VEXE)
	process.set_args(['-d', 'sqlite', '-d', 'use_openssl', '-o', binary, '.'])
	process.set_redirect_stdio_merged()
	process.run()
	// Drain compiler output while it is running. Waiting first can deadlock when
	// a failed build emits more diagnostics than the pipe buffer can hold.
	output := process.stdout_slurp()
	process.wait()
	exit_code := process.code
	process.close()
	if exit_code != 0 {
		return error('Could not compile Gitly (${exit_code}): ${output}')
	}
	ilog('Compiled isolated Gitly binary, size: ${os.file_size(binary)}')
}

fn wait_gitly(mut process os.Process) ! {
	for waiting_cycles := 0; waiting_cycles < 50; waiting_cycles++ {
		ilog('\twait: ${waiting_cycles}')
		time.sleep(100 * time.millisecond)
		if !process.is_alive() {
			return error('Gitly exited before it became ready')
		}
		http.get(prepare_url('')) or { continue }
		return
	}
	return error('Timed out waiting for Gitly to start')
}

fn prepare_url(path string) string {
	return 'http://127.0.0.1:${first_run_port()}/${path}'
}

fn test_index_page() {
	ilog("Ensure gitly's main page is up")
	index_page_result := http.fetch(url: prepare_url(''), allow_redirect: false) or {
		exit_with_message(err.str())
	}
	assert index_page_result.status_code == 302
	assert index_page_result.header.get(.location) or { '' } == '/register'
}

fn test_register_page() {
	ilog('Ensure /register serves the initial administrator registration form')
	register_page := http.get(prepare_url('register')) or { exit_with_message(err.str()) }
	assert register_page.status_code == 200
	assert register_page.body.contains("<form id='register-form' method='post' action='/register'>")
	assert register_page.body.contains('<html>')
	assert register_page.body.contains('</html>')
	assert register_page.body.contains('<meta name="description" content="Open-source development platform written in V">')

	ilog('Ensure there is a welcome and register message')
	assert register_page.body.contains('Register an admin account')
	assert register_page.body.contains("Welcome to Gitly! Looks like you've just set it up, you'll need to register")
	ilog('Ensure there is a Register button')
	assert register_page.body.contains("<input type='submit' value='Register'>")

	// Make sure no one's logged in
	assert register_page.body.contains("<a href='/login' class='login-button'>Log in</a>")
}

fn test_pricing_visibility() {
	ilog('Check pricing on gitly.org and a self-hosted domain')
	for host in ['gitly.org', 'gitly.example'] {
		show_pricing := host == 'gitly.org'
		header := http.new_header(key: .host, value: host)
		home := http.fetch(url: prepare_url(''), header: header, allow_redirect: false) or {
			exit_with_message(err.str())
		}
		assert home.status_code == 200
		assert home.body.contains('href="/pricing"') == show_pricing
		assert home.body.contains('$5/user/month') == show_pricing

		for path in ['pricing', 'prcing'] {
			pricing := http.fetch(url: prepare_url(path), header: header, allow_redirect: false) or {
				exit_with_message(err.str())
			}
			expected_status := if show_pricing { 200 } else { 404 }
			assert pricing.status_code == expected_status
			assert pricing.body.contains('class="content pricing-page"') == show_pricing
		}
	}
}

// returns headers and token
fn register_user(username string, password string, email string) !(http.Header, string) {
	response := http.post(prepare_url('register'),
		'username=${username}&password=${password}&email=${email}&no_redirect=1') or { return err }

	mut token := ''
	for val in response.header.values(.set_cookie) {
		token = val.find_between('token=', ';')
	}

	return response.header, token
}

fn test_static_served() {
	ilog('Ensure that static css is served')
	css := http.get(prepare_url('css/gitly.css')) or { exit_with_message(err.str()) }

	assert css.status_code != 404
	assert css.body.contains('body')
	assert css.body.contains('html')
}

fn test_admin_panel(token string) ! {
	ilog('Check administrator navigation, access control, and maintenance jobs')
	_, member_token := register_user('panel-member', '1234zxcv', 'panel-member@example.com')!
	assert member_token != ''
	maintenance_path := 'admin/maintenance/repository-health'
	for unauthorized_token in ['', member_token] {
		page := http.fetch(
			url:            prepare_url('admin')
			cookies:        {
				'token': unauthorized_token
			}
			allow_redirect: false
		)!
		assert page.status_code == 302
		assert page.header.get(.location) or { '' } == '/'
		assert !page.body.contains('Maintenance operations')
		denied := http.fetch(
			method:         .post
			url:            prepare_url(maintenance_path)
			cookies:        {
				'token': unauthorized_token
			}
			allow_redirect: false
		)!
		assert denied.status_code == 302
		assert denied.header.get(.location) or { '' } == '/'
	}

	cookies := {
		'token': token
	}
	for path, heading in {
		'admin':                         'Dashboard'
		'admin/users':                   'User accounts'
		'admin/settings':                'Settings'
		'admin/statistics':              'Statistics'
		'admin/platform':                'Platform'
		'admin/inventory/repositories':  'Repositories'
		'admin/inventory/organizations': 'Organizations'
	} {
		page := http.fetch(url: prepare_url(path), cookies: cookies, allow_redirect: false)!
		assert page.status_code == 200
		assert page.header.get(.cache_control) or { '' } == 'no-store'
		assert page.body.contains('<h1>${heading}</h1>')
		assert page.body.contains('aria-label="Administration"')
		match path {
			'admin' {
				assert page.body.contains('Maintenance operations')
			}
			'admin/inventory/repositories' {
				assert page.body.contains('bob/test1</a>')
			}
			'admin/inventory/organizations' {
				assert page.body.contains('No organizations yet.')
			}
			else {}
		}
	}
	cross_site := http.fetch(
		method:         .post
		url:            prepare_url(maintenance_path)
		cookies:        cookies
		header:         http.new_header(key: .origin, value: 'https://example.com')
		allow_redirect: false
	)!
	assert cross_site.status_code == 403

	queued := http.fetch(
		method:         .post
		url:            prepare_url(maintenance_path)
		cookies:        cookies
		allow_redirect: false
	)!
	assert queued.status_code == 302
	location := queued.header.get(.location) or { '' }
	assert location.starts_with('/admin/platform#job-')
	job_row := 'id="${location.all_after('#')}"'
	for _ in 0 .. 40 {
		platform := http.fetch(url: prepare_url('admin/platform'), cookies: cookies)!
		assert platform.body.contains(job_row)
		job_html := platform.body.all_after(job_row).all_before('</li>')
		assert job_html.contains('Repository health')
		assert !job_html.contains('>failed<')
		if job_html.contains('>complete<') {
			return
		}
		time.sleep(250 * time.millisecond)
	}
	return error('Repository health job did not complete')
}

fn test_user_page(username string) {
	ilog('Testing the new user /${username} page is up after registration')
	user_page_result := http.get(prepare_url(username)) or { exit_with_message(err.str()) }

	assert user_page_result.body.contains('<span class="user-profile__full-name">${username}</span>')
}

fn image_settings_request(method http.Method, path string, token string, body string, content_type string) !http.Response {
	return http.fetch(
		method:         method
		url:            prepare_url(path)
		cookies:        {
			'token': token
		}
		header:         http.new_header(key: .content_type, value: content_type)
		data:           body
		allow_redirect: false
	)
}

fn upload_settings_image(path string, token string, image string) !http.Response {
	boundary := 'gitly-image-test-boundary'
	body := '--${boundary}\r\nContent-Disposition: form-data; name="file"; filename="test.png"\r\nContent-Type: image/png\r\n\r\n${image}\r\n--${boundary}--\r\n'
	return image_settings_request(.post, path, token, body, 'multipart/form-data; boundary=${boundary}')
}

fn test_image_settings(token string, username string, repo_name string) ! {
	ilog('Test self-hosted profile pictures and repository logos')
	form_type := 'application/x-www-form-urlencoded'
	image := os.read_file('static/assets/default_avatar.png')!
	legacy := http.get(prepare_url('avatars/legacy.png'))!
	assert legacy.status_code == 200
	assert legacy.body == image

	profile_settings := '${username}/settings'
	profile_upload := '${profile_settings}/avatar'
	profile := image_settings_request(.get, profile_settings, token, '', form_type)!
	assert profile.body.contains('Upload picture')
	assert upload_settings_image(profile_upload, '', image)!.status_code == 404
	bad_profile := upload_settings_image(profile_upload, token, 'invalid image')!
	assert bad_profile.status_code == 400
	assert bad_profile.body.contains('does not match its image type')
	assert upload_settings_image(profile_upload, token, image)!.status_code == 303
	page := http.get(prepare_url(username))!
	avatar := page.body.find_between('src="/avatars/-/', '"')
	assert avatar != ''
	avatar_path := 'avatars/-/${avatar}'
	picture := http.get(prepare_url(avatar_path))!
	assert picture.status_code == 200
	assert (picture.header.get(.content_type) or { '' }) == 'image/png'
	assert picture.body == image

	// The existing JSON API uses the same storage and replaces the active image.
	api_result := upload_settings_image('api/v1/users/avatar', token, image)!
	assert api_result.status_code == 200
	assert api_result.body.contains('"success":true')
	assert http.get(prepare_url(avatar_path))!.status_code == 404
	updated_profile := http.get(prepare_url(username))!
	new_avatar := updated_profile.body.find_between('src="/avatars/-/', '"')
	assert new_avatar != '' && new_avatar != avatar
	assert image_settings_request(.post, profile_upload, token, 'action=remove', form_type)!.status_code == 303
	assert http.get(prepare_url('avatars/-/${new_avatar}'))!.status_code == 404
	assert http.get(prepare_url(username))!.body.contains('src="/assets/default_avatar.png"')

	repo := '${username}/${repo_name}'
	repo_settings := '${repo}/settings'
	logo_upload := '${repo_settings}/logo'
	logo_path := '${repo}/-/logo'
	settings := image_settings_request(.get, repo_settings, token, '', form_type)!
	assert settings.body.contains('Upload logo')
	assert upload_settings_image(logo_upload, '', image)!.status_code == 404
	_, other_token := register_user('logo-reader', '1234zxcv', 'logo-reader@example.com')!
	assert other_token != ''
	assert upload_settings_image(logo_upload, other_token, image)!.status_code == 404
	assert upload_settings_image(profile_upload, other_token, image)!.status_code == 404
	assert upload_settings_image(logo_upload, token, image)!.status_code == 303
	assert http.get(prepare_url(repo))!.body.contains('src="/${logo_path}"')
	logo := http.get(prepare_url(logo_path))!
	assert logo.status_code == 200
	assert (logo.header.get(.content_type) or { '' }) == 'image/png'
	assert (logo.header.get(.cache_control) or { '' }) == 'no-store'
	assert logo.body == image
	assert upload_settings_image(logo_upload, token, 'x'.repeat(1024 * 1024 + 1))!.status_code == 413
	assert http.get(prepare_url(logo_path))!.body == image

	visibility := image_settings_request(.post, repo_settings, token,
		'repo_visibility=private&primary_branch=main&description=test', form_type)!
	assert visibility.status_code == 302
	assert http.get(prepare_url(logo_path))!.status_code == 404
	assert image_settings_request(.get, logo_path, other_token, '', form_type)!.status_code == 404
	assert image_settings_request(.get, logo_path, token, '', form_type)!.body == image
	assert image_settings_request(.post, logo_upload, token, 'action=remove', form_type)!.status_code == 303
	assert image_settings_request(.get, logo_path, token, '', form_type)!.status_code == 404
}

fn test_repo_page(username string, repo_name string) {
	ilog('Testing the new repo /${username}/${repo_name} page is up')
	repo_page_result := http.get(prepare_url('${username}/${repo_name}')) or {
		exit_with_message(err.str())
	}

	assert repo_page_result.status_code == 200
}

fn test_repo_link_preview(username string, repo_name string, description string) ! {
	page := http.get(prepare_url('${username}/${repo_name}'))!
	assert page.status_code == 200
	assert page.body.contains('<meta property="og:title" content="${username}/${repo_name} - Gitly">')
	assert html.unescape(page.body.find_between('<meta property="og:description" content="',
		'"')) == description
	assert html.unescape(page.body.find_between('<meta name="description" content="',
		'"')) == description
}

fn test_branch_page(username string, repo_name string, branch_name string) {
	ilog('Testing the new branch /${username}/${repo_name}/tree/${branch_name} page is up')
	branch_page_result := http.get(prepare_url('${username}/${repo_name}/tree/${branch_name}')) or {
		exit_with_message(err.str())
	}

	assert branch_page_result.status_code == 200
}

fn test_repos_page(username string) {
	ilog('Testing the new repos /${username}/repos page is up')
	repos_page_result := http.get(prepare_url('${username}/repos')) or {
		exit_with_message(err.str())
	}

	assert repos_page_result.status_code == 200
}

fn test_contributors_page(username string, repo_name string) {
	ilog('Testing the new contributors /${username}/${repo_name}/contributors page is up')
	contributors_page_result := http.get(prepare_url('${username}/${repo_name}/contributors')) or {
		exit_with_message(err.str())
	}

	assert contributors_page_result.status_code == 200
}

fn test_commits_page(username string, repo_name string, branch_name string) {
	ilog('Testing the new commits /${username}/${repo_name}/${branch_name}/commits/1 page is up')
	// Doesn't work with commits/[no 1]
	commits_page_result := http.get(prepare_url('${username}/${repo_name}/${branch_name}/commits/1')) or {
		exit_with_message(err.str())
	}

	assert commits_page_result.status_code == 200
}

fn test_branches_page(username string, repo_name string) {
	ilog('Testing the new branches /${username}/${repo_name}/branches page is up')
	branches_page_result := http.get(prepare_url('${username}/${repo_name}/branches')) or {
		exit_with_message(err.str())
	}

	assert branches_page_result.status_code == 200
}

fn test_api_branches_count(username string, repo_name string) {
	ilog('Testing if api/v1/${username}/${repo_name}/branches/count works')
	api_branches_count_result := http.get(prepare_url('api/v1/${username}/${repo_name}/branches/count')) or {
		exit_with_message(err.str())
	}
	// api_branches_count_result := http.fetch(
	// 	method:  .get
	// 	url:     prepare_url("api/v1/${username}/${repo_name}/branches/count")
	// ) or { exit_with_message(err.str()) }

	assert api_branches_count_result.status_code == 200

	response_json := json2.decode[api.ApiBranchCount](api_branches_count_result.body) or {
		exit_with_message(err.str())
	}
	assert response_json.result > 0
}

fn test_refs_page(username string, repo_name string) {
	ilog('Testing the new refs /${username}/${repo_name}/info/refs page is up')
	refs_page_result := http.get(prepare_url('${username}/${repo_name}/info/refs')) or {
		exit_with_message(err.str())
	}

	assert refs_page_result.status_code == 200
}

fn test_oauth_page() {
	ilog('Testing the new oauth /oauth page is up')
	oauth_page_result := http.get(prepare_url('oauth')) or { exit_with_message(err.str()) }

	assert oauth_page_result.status_code == 200
}

fn test_repo_tree(username string, repo_name string, branch_name string, path string) {
	ilog('Testing the new tree /${username}/${repo_name}/tree/${branch_name}/${path} page is up')
	repo_tree_result := http.get(prepare_url('${username}/${repo_name}/tree/${branch_name}/${path}')) or {
		exit_with_message(err.str())
	}

	assert repo_tree_result.status_code == 200
}

// fn test_issues_page(username string) {
// 	test_endpoint_page("${username}/issues", 'issues')
// }

fn test_stars_page(username string) {
	ilog('Testing the new stars /${username}/stars page is up')
	stars_page_result := http.get(prepare_url('${username}/stars')) or {
		exit_with_message(err.str())
	}

	assert stars_page_result.status_code == 200
}

fn test_settings_page(username string) {
	ilog('Testing the new settings /${username}/settings page is up')
	settings_page_result := http.get(prepare_url('${username}/settings')) or {
		exit_with_message(err.str())
	}

	assert settings_page_result.status_code == 200
}

fn test_blob_page(username string, repo_name string, branch_name string, path string) {
	url := '${username}/${repo_name}/blob/${branch_name}/${path}'
	ilog('Testing the new blob /${url} page is up')
	blob_page_result := http.fetch(http.FetchConfig{
		method: .get
		url:    prepare_url(url)
	}) or { exit_with_message(err.str()) }

	assert blob_page_result.status_code == 200
	assert blob_page_result.body.str().contains('m := r.match_str')
}

fn test_repo_settings_page(username string, repo_name string) {
	test_endpoint_page('${username}/${repo_name}/settings', 'settings')
}

fn test_endpoint_page(endpoint string, pagename string) {
	ilog('Testing the new ${pagename} /${endpoint} page is up')
	endpoint_result := http.get(prepare_url('${endpoint}')) or { exit_with_message(err.str()) }

	assert endpoint_result.status_code == 200
}

fn test_login_with_token(username string, token string) {
	ilog('Try to login in with `${username}` user token')

	login_result := http.fetch(http.FetchConfig{
		method:  .get
		cookies: {
			'token': token
		}
		url:     prepare_url(username)
	}) or { exit_with_message(err.str()) }

	ilog('Ensure that after login, there is a signed in as `${username}` message')

	assert login_result.body.contains('<span>Signed in as</span>')
	assert login_result.body.contains("<a href='/${username}'>${username}</a>")
}

fn test_create_repo(token string, name string, clone_url string, description string) {
	repo_visibility := 'public'

	response := http.fetch(http.FetchConfig{
		method:  .post
		cookies: {
			'token': token
		}
		url:     prepare_url('new')
		data:    'name=${name}&description=${urllib.query_escape(description)}&clone_url=${clone_url}&repo_visibility=${repo_visibility}&no_redirect=1'
	}) or { exit_with_message(err.str()) }

	assert response.status_code == 200
	assert response.body == 'ok'
}

fn get_repo_commit_count(token string, username string, repo_name string, branch_name string) int {
	response := http.fetch(http.FetchConfig{
		method:  .get
		cookies: {
			'token': token
		}
		url:     prepare_url('api/v1/${username}/${repo_name}/${branch_name}/commits/count')
	}) or { exit_with_message(err.str()) }

	response_json := json2.decode[api.ApiCommitCount](response.body) or {
		exit_with_message(err.str())
	}
	return response_json.result
}

fn wait_for_repo_commits(token string, username string, repo_name string, branch_name string) bool {
	for _ in 0 .. 120 {
		if get_repo_commit_count(token, username, repo_name, branch_name) > 0 {
			return true
		}
		time.sleep(500 * time.millisecond)
	}
	return false
}

fn get_repo_issue_count(token string, username string, repo_name string) int {
	response := http.fetch(http.FetchConfig{
		method:  .get
		cookies: {
			'token': token
		}
		url:     prepare_url('api/v1/${username}/${repo_name}/issues/count')
	}) or { exit_with_message(err.str()) }

	response_json := json2.decode[api.ApiIssueCount](response.body) or {
		exit_with_message(err.str())
	}

	return response_json.result
}

fn get_repo_branch_count(token string, username string, repo_name string) int {
	response := http.fetch(http.FetchConfig{
		method:  .get
		cookies: {
			'token': token
		}
		url:     prepare_url('api/v1/${username}/${repo_name}/branches/count')
	}) or { exit_with_message(err.str()) }

	response_json := json2.decode[api.ApiBranchCount](response.body) or {
		exit_with_message(err.str())
	}

	return response_json.result
}
