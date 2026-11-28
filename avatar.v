module main

import net.http
import os
import rand
import veb

const default_avatar_name = 'default_avatar.png'
const assets_path = 'assets'
const avatar_max_file_size = 1 * 1024 * 1024 // 1 megabyte
const profile_pictures_dir = 'profile-pictures'
const profile_picture_prefix = '-/'

const supported_mime_types = [
	'image/jpeg',
	'image/png',
	'image/webp',
]

fn validate_avatar_content_type(content_type string) bool {
	return supported_mime_types.contains(content_type)
}

fn extract_file_extension_from_mime_type(mime_type string) !string {
	is_valid_mime_type := validate_avatar_content_type(mime_type)

	if !is_valid_mime_type {
		return error('MIME type is not supported')
	}

	mime_parts := mime_type.split('/')

	return mime_parts[1]
}

fn validate_avatar_file_size(content string) bool {
	return content.len > 0 && content.len <= avatar_max_file_size
}

fn validate_avatar_content(content_type string, content string) bool {
	bytes := content.bytes()
	return match content_type {
		'image/png' {
			bytes.len >= 8 && bytes[..8] == [u8(0x89), `P`, `N`, `G`, `\r`, `\n`, u8(0x1a), `\n`]
		}
		'image/jpeg' {
			bytes.len >= 3 && bytes[0] == 0xff && bytes[1] == 0xd8 && bytes[2] == 0xff
		}
		'image/webp' {
			bytes.len >= 12 && bytes[..4].bytestr() == 'RIFF' && bytes[8..12].bytestr() == 'WEBP'
		}
		else {
			false
		}
	}
}

fn uploaded_image(files []http.FileData) !http.FileData {
	if files.len != 1 || files[0].data == '' {
		return error_with_code('Choose one image to upload', int(http.Status.bad_request))
	}
	file := files[0]
	if !validate_avatar_file_size(file.data) {
		return error_with_code('Images must be 1 MB or smaller', int(http.Status.request_entity_too_large))
	}
	if !validate_avatar_content_type(file.content_type) {
		return error_with_code('Choose a PNG, JPEG, or WebP image', int(http.Status.bad_request))
	}
	if !validate_avatar_content(file.content_type, file.data) {
		return error_with_code('The uploaded file does not match its image type', int(http.Status.bad_request))
	}
	return file
}

fn (app App) build_avatar_file_url(avatar_filename string) string {
	return '/avatars/${avatar_filename}'
}

fn image_file_type(filename string) ?string {
	if filename == '' || filename.starts_with('.') || filename.bytes().any(!it.is_alnum()
		&& it !in [`-`, `_`, `.`]) {
		return none
	}
	return match os.file_ext(filename).to_lower() {
		'.png' { 'image/png' }
		'.jpeg', '.jpg' { 'image/jpeg' }
		'.webp' { 'image/webp' }
		else { none }
	}
}

// Keep existing avatar URLs working. New images are served by their own routes
// so the static handler cannot expose repository logos or retain stale mappings.
fn (mut app App) register_legacy_avatars() ! {
	for filename in os.ls(app.config.avatars_path)! {
		_ = image_file_type(filename) or { continue }
		path := os.join_path(app.config.avatars_path, filename)
		if os.is_file(path) {
			app.serve_static(app.build_avatar_file_url(filename), path)!
		}
	}
}

fn (app App) prepare_user_avatar_url(avatar_filename_or_url string) string {
	if avatar_filename_or_url.starts_with('http') {
		return avatar_filename_or_url
	}
	if avatar_filename_or_url in ['', default_avatar_name] {
		return '/${assets_path}/${default_avatar_name}'
	}
	return app.build_avatar_file_url(avatar_filename_or_url)
}

fn is_local_profile_picture(avatar string) bool {
	return avatar !in ['', default_avatar_name] && !avatar.starts_with('http')
}

// Publish each upload at a fresh path before pointing the database at it.
fn (app &App) store_uploaded_image(directory string, owner_id int, file http.FileData) !string {
	extension := extract_file_extension_from_mime_type(file.content_type)!
	filename := '${owner_id}-${rand.ulid()}.${extension}'
	image_dir := os.join_path(app.config.avatars_path, directory)
	os.mkdir_all(image_dir)!
	path := os.join_path(image_dir, filename)
	tmp_path := '${path}.tmp'
	defer {
		os.rm(tmp_path) or {}
	}
	os.write_file(tmp_path, file.data)!
	os.rename(tmp_path, path)!
	return filename
}

fn (mut app App) remove_uploaded_image(directory string, filename string) {
	_ = image_file_type(filename) or { return }
	path := os.join_path(app.config.avatars_path, directory, filename)
	os.rm(path) or {
		if os.exists(path) {
			app.warn('Could not remove ${directory} image ${filename}: ${err}')
		}
	}
}

fn (app &App) serve_uploaded_image(mut ctx Context, directory string, filename string) veb.Result {
	content_type := image_file_type(filename) or { return ctx.not_found() }
	path := os.join_path(app.config.avatars_path, directory, filename)
	ctx.set_content_type(content_type)
	return ctx.file(path)
}

@['/avatars/-/:filename'; get; head]
pub fn (mut app App) profile_picture(mut ctx Context, filename string) veb.Result {
	ctx.set_header(.cache_control, 'no-store')
	user_id := filename.all_before('-').int()
	if user_id <= 0 {
		return ctx.not_found()
	}
	avatar := '${profile_picture_prefix}${filename}'
	count := sql app.db {
		select count from User where id == user_id && avatar == avatar && is_registered == true
		&& is_blocked == false
	} or { return ctx.not_found() }
	if count == 0 {
		return ctx.not_found()
	}
	return app.serve_uploaded_image(mut ctx, profile_pictures_dir, filename)
}

fn (mut app App) save_profile_picture(user User, file http.FileData) ! {
	filename := app.store_uploaded_image(profile_pictures_dir, user.id, file)!
	app.set_profile_picture(user, '${profile_picture_prefix}${filename}') or {
		app.remove_uploaded_image(profile_pictures_dir, filename)
		return err
	}
}

fn (mut app App) set_profile_picture(user User, avatar string) ! {
	rows := db_exec_param_values(mut app.db, "update ${sql_table('User')} set avatar = ${db_parameter_marker(0)}
		where id = ${db_parameter_marker(1)} and coalesce(avatar, '') = ${db_parameter_marker(2)}
		returning id",
		[avatar, user.id.str(), user.avatar])!
	if rows.len != 1 {
		return error('profile picture changed while saving')
	}
	if user.avatar.starts_with(profile_picture_prefix) {
		app.remove_uploaded_image(profile_pictures_dir, user.avatar.all_after('/'))
	}
}
