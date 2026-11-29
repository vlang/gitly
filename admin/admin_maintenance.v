module main

import git

fn (mut app App) check_repository_connectivity() ! {
	batch_size := 100
	ready_status := RepoStatus.done
	mut last_id := 0
	mut failed := 0
	mut examples := []string{cap: 5}
	for {
		repos := sql app.db {
			select from Repo where id > last_id && is_deleted == false && status == ready_status order by id limit batch_size
		}!
		for repo in repos {
			result := git.Git.exec(['--git-dir=${repo.git_dir}', 'fsck', '--connectivity-only',
				'--no-dangling'])
			if result.exit_code != 0 {
				failed++
				if examples.len < 5 {
					examples << '${repo.user_name}/${repo.name}'
				}
			}
		}
		if repos.len < batch_size {
			break
		}
		last_id = repos.last().id
	}
	if failed > 0 {
		return error('Repository connectivity check failed for ${failed} repositories, including ${examples.join(', ')}.')
	}
}
