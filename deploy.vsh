#!/usr/bin/env -S v run

import os

const server = 'gitly'
const remote_path = '/var/www/gitly'
const local_binary = 'gitly_linux'
const stylesheet = 'static/css/gitly.css'

fn main() {
	args := os.args[1..]
	if args == ['--help'] || args == ['-h'] {
		println('Usage: v run deploy.vsh [--build-only]')
		println('Builds the Linux amd64 binary and stylesheet, then deploys to ${server}.')
		println('Use --build-only to update ${local_binary} and ${stylesheet} locally.')
		return
	}
	if args.len > 0 && args != ['--build-only'] {
		eprintln('Usage: v run deploy.vsh [--build-only]')
		exit(1)
	}
	deploy(args.len == 1) or {
		eprintln('Gitly deployment failed: ${err}')
		exit(1)
	}
}

fn deploy(build_only bool) ! {
	os.chdir(os.dir(@FILE))!
	// A private staging directory also gives each run a short SSH socket path.
	temporary := os.exec(['mktemp', '-d', '/tmp/gitly-deploy.XXXXXXXX'])
	if temporary.exit_code != 0 {
		return error('could not create the deployment staging directory: ${temporary.output}')
	}
	stage := temporary.output.trim_space()
	defer {
		os.rmdir_all(stage) or { eprintln('Could not remove ${stage}: ${err}') }
	}

	staged_static := '${stage}/static'
	staged_css := '${stage}/${stylesheet}'
	staged_binary := '${stage}/${local_binary}'
	os.mkdir_all(os.dir(staged_css))!
	if !build_only {
		run(['rsync', '-a', '--exclude=/css/gitly.css', 'static/', '${staged_static}/'])!
	}
	build_stylesheet(staged_css)!
	build_linux_binary(staged_binary)!
	if build_only {
		os.mv(staged_css, stylesheet)!
		os.mv(staged_binary, local_binary)!
		println('Built ${local_binary} and ${stylesheet}.')
		return
	}

	socket := '${stage}/ssh'
	ssh := ['ssh', '-S', socket]
	println('Opening shared SSH connection...')
	run([...ssh, '-o', 'ControlMaster=yes', '-o', 'ControlPersist=5m', '-fN', server])!
	defer {
		os.exec([...ssh, '-O', 'exit', server])
	}

	rsync := ['rsync', '-avz', '-e', 'ssh -S ${socket}']
	run([...rsync, '${staged_static}/', '${server}:${remote_path}/static/'])!
	run([...rsync, 'translations/', '${server}:${remote_path}/translations/'])!
	run([...rsync, staged_binary, '${server}:${remote_path}/gitly'])!
	run([...ssh, server, 'sudo systemctl restart gitly'])!
	println('Deployment successful.')
}

fn build_stylesheet(output string) ! {
	source := 'static/css/gitly.scss'
	if sassc := os.find_abs_path_of_executable('sassc') {
		run([sassc, source, output])!
	} else if sass := os.find_abs_path_of_executable('sass') {
		run([sass, '--no-source-map', source, output])!
	} else {
		return error('install sassc or Dart Sass (sass) to compile ${source}')
	}
	if os.file_size(output) == 0 {
		return error('stylesheet compiler did not produce ${output}')
	}
}

fn build_linux_binary(output string) ! {
	// The server handles concurrent requests that share database and Git state.
	mut args := [@VEXE, '-os', 'linux', '-arch', 'amd64', '-d', 'use_openssl', '-gc', 'boehm',
		'-cflags', '-O2']
	$if macos {
		args << ['-cc', 'clang']
	}
	run([...args, '-o', output, '.'])!
	if os.file_size(output) == 0 || !os.is_executable(output) {
		return error('V did not produce an executable at ${output}')
	}
}

fn run(args []string) ! {
	println('>>> ${args.map(os.quoted_path(it)).join(' ')}')
	result := os.exec(args)
	if result.output != '' {
		print(result.output)
	}
	if result.exit_code != 0 {
		return error('${args[0]} exited with status ${result.exit_code}')
	}
}
