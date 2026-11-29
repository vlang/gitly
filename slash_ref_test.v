module main

import git
import os

fn slash_ref_git(repo_dir string, args []string) string {
	result := git.Git.exec_in_dir(repo_dir, args)
	if result.exit_code != 0 {
		panic('git ${args} failed: ${result.output}')
	}
	return result.output.trim_space()
}

fn create_slash_ref_repo(repo_dir string, with_commit bool) {
	os.rmdir_all(repo_dir) or {}
	os.mkdir_all(repo_dir) or { panic(err) }
	slash_ref_git(repo_dir, ['init', '-b', 'main'])
	if !with_commit {
		return
	}
	slash_ref_git(repo_dir, ['config', 'user.name', 'Ref Test'])
	slash_ref_git(repo_dir, ['config', 'user.email', 'ref-test@example.com'])
	os.mkdir_all(os.join_path(repo_dir, 'src')) or { panic(err) }
	os.write_file(os.join_path(repo_dir, 'README.md'), 'hello\n') or { panic(err) }
	os.write_file(os.join_path(repo_dir, 'src', 'main.v'), 'fn main() {}\n') or { panic(err) }
	slash_ref_git(repo_dir, ['add', '.'])
	slash_ref_git(repo_dir, ['commit', '-m', 'initial'])
	slash_ref_git(repo_dir, ['branch', 'feature/api'])
	slash_ref_git(repo_dir, ['tag', 'release/v1'])
	slash_ref_git(repo_dir, ['tag', 'feature/api'])
}

fn test_resolve_repo_ref_path_supports_slash_branches_tags_and_hashes() {
	repo_dir := os.join_path(os.temp_dir(), 'gitly_slash_ref_${os.getpid()}')
	create_slash_ref_repo(repo_dir, true)
	defer {
		os.rmdir_all(repo_dir) or {}
	}
	repo := Repo{
		git_dir:        repo_dir
		primary_branch: 'main'
	}

	branch_root := resolve_repo_ref_path(repo, 'feature/api', false) or {
		panic('slash branch did not resolve')
	}
	assert branch_root.ref_name == 'feature/api'
	assert branch_root.path == ''

	branch_file := resolve_repo_ref_path(repo, 'feature/api/src/main.v', true) or {
		panic('file below slash branch did not resolve')
	}
	assert branch_file.ref_name == 'feature/api'
	assert branch_file.path == 'src/main.v'

	tag_file := resolve_repo_ref_path(repo, 'release/v1/README.md', true) or {
		panic('file below slash tag did not resolve')
	}
	assert tag_file.ref_name == 'refs/tags/release/v1'
	assert tag_file.path == 'README.md'

	// Short ambiguous names select the branch. The fully-qualified spelling is
	// the stable way to select a same-named tag.
	ambiguous := resolve_repo_ref_path(repo, 'feature/api/README.md', true) or {
		panic('ambiguous short ref did not resolve')
	}
	assert ambiguous.ref_name == 'feature/api'
	explicit_tag := resolve_repo_ref_path(repo, 'refs/tags/feature/api/README.md', true) or {
		panic('explicit same-named tag did not resolve')
	}
	assert explicit_tag.ref_name == 'refs/tags/feature/api'
	assert explicit_tag.path == 'README.md'

	hash := slash_ref_git(repo_dir, ['rev-parse', 'HEAD'])
	hash_file := resolve_repo_ref_path(repo, '${hash}/README.md', true) or {
		panic('file below commit hash did not resolve')
	}
	assert hash_file.ref_name == hash
	assert hash_file.path == 'README.md'

	if _ := resolve_repo_ref_path(repo, 'missing/ref/README.md', true) {
		assert false, 'unknown refs must not resolve'
	}
	if _ := resolve_repo_ref_path(repo, 'feature/api/../secret', false) {
		assert false, 'unsafe repository paths must not resolve'
	}
}

fn test_resolve_repo_ref_path_allows_only_unborn_default_branch_root() {
	repo_dir := os.join_path(os.temp_dir(), 'gitly_unborn_ref_${os.getpid()}')
	create_slash_ref_repo(repo_dir, false)
	defer {
		os.rmdir_all(repo_dir) or {}
	}
	repo := Repo{
		git_dir:        repo_dir
		primary_branch: 'main'
	}

	root := resolve_repo_ref_path(repo, 'main', false) or {
		panic('unborn default branch did not resolve')
	}
	assert root.ref_name == 'main'
	assert root.path == ''
	if _ := resolve_repo_ref_path(repo, 'main/README.md', false) {
		assert false, 'unborn branch paths must not resolve'
	}
	if _ := resolve_repo_ref_path(repo, 'other', false) {
		assert false, 'unknown unborn branch must not resolve'
	}
}

fn test_repository_markdown_keeps_relative_links_on_the_current_ref() {
	repo_dir := os.join_path(os.temp_dir(), 'gitly_markdown_ref_${os.getpid()}')
	create_slash_ref_repo(repo_dir, true)
	defer {
		os.rmdir_all(repo_dir) or {}
	}
	repo := Repo{
		git_dir:   repo_dir
		user_name: 'vlang'
		name:      'gitly'
	}
	ref := resolve_repo_ref_path(repo, 'feature/api', false) or { panic('branch did not resolve') }
	assert render_readme(repo, ref, File{ name: 'README.md' }) == '<p>hello</p>'
	source := '# Build **and** `run` &amp; test!\n\n## Café\n\n## Café\n\n' +
		'[root README](/README.md#build-and-run-test)\n' +
		'[local file](main.v?x=1&y=2#L1 "Go to source")\n' +
		'[directory](../src)\n' +
		'![screenshot](../assets/app%20%231.png)\n' +
		'[section](#café)\n' +
		'[external](https://example.com/README.md)\n' +
		'[unsafe](javascript:alert%281%29)\n' +
		'\n`[literal](main.v)`\n\n' +
		'<div align="center">\n<h2 dir="auto">HTML heading</h2>\n' +
		'<a title="Raw link" href="main.v"><img alt="Logo" src="../logo.svg"></a>\n</div>'
	rendered := render_repo_markdown(repo, ref, 'src', source)
	assert rendered.contains('id="build-and-run--test"')
	assert rendered.contains('id="café"')
	assert rendered.contains('id="café-1"')
	assert rendered.contains('href="/vlang/gitly/blob/feature/api/README.md#build-and-run-test"')
	assert rendered.contains('href="/vlang/gitly/blob/feature/api/src/main.v?x=1&amp;y=2#L1" title="Go to source"')
	assert rendered.contains('href="/vlang/gitly/tree/feature/api/src"')
	assert rendered.contains('src="/vlang/gitly/raw/feature/api/assets/app%20%231.png"')
	assert rendered.contains('href="#caf%C3%A9"')
	assert rendered.contains('href="https://example.com/README.md"')
	assert !rendered.contains('href="javascript:')
	assert rendered.contains('<code>[literal](main.v)</code>')
	assert rendered.contains('<h2 dir="auto" id="html-heading">')
	assert rendered.contains('<a href="/vlang/gitly/blob/feature/api/src/main.v" title="Raw link"><img src="/vlang/gitly/raw/feature/api/logo.svg" alt="Logo">')
}
