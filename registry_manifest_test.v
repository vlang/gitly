module main

import config
import crypto.sha256
import os

fn registry_model_test_app(root string) !&App {
	os.mkdir_all(root)!
	conf := config.Config{
		repo_storage_path:   os.join_path(root, 'repos')
		object_storage_path: os.join_path(root, 'objects')
		sqlite:              config.SqliteConfig{
			path: os.join_path(root, 'registry.sqlite')
		}
	}
	mut app := &App{
		db:     connect_db(conf)!
		config: conf
	}
	app.create_tables()!
	app.migrate_tables()!
	user := User{ id: 1, username: 'owner', is_registered: true }
	sql app.db {
		insert user into User
	}!
	for id, name in ['image', 'other'] {
		app.add_repo(Repo{
			id:        id + 1
			user_id:   user.id
			user_name: user.username
			name:      name
			is_public: true
			status:    .done
		})!
	}
	return app
}

fn registry_model_image(config_blob PlatformBlob, version string) []u8 {
	return '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"sha256:${config_blob.oid}","size":${config_blob.size}},"layers":[],"annotations":{"version":"${version}"}}'.bytes()
}

fn test_registry_tag_updates_preserve_digest_aliases_protection_and_restart() {
	$if sqlite ? {
		root := os.join_path(os.temp_dir(), 'gitly_registry_model_${os.getpid()}')
		os.rmdir_all(root) or {}
		mut app := registry_model_test_app(root)!
		defer {
			app.db.close() or {}
			os.rmdir_all(root) or {}
		}
		repo := app.find_repo_by_id(1) or { panic('test repository is missing') }
		config_blob := app.upload_container_blob(repo, 1, '{}'.bytes())!
		first_bytes := registry_model_image(config_blob, 'first')
		first := app.publish_container_manifest(repo, 1, repo.name, 'latest', registry_image_media_types[0], first_bytes)!
		_, pulled := app.pull_container_manifest(repo.id, repo.name, first.digest)!
		assert pulled == first_bytes
		assert first.digest == 'sha256:${sha256.sum(first_bytes).hex()}'
		assert app.list_container_manifests(repo.id).len == 1

		// Legacy tag-only rows remain readable and retain their old digest on retag.
		sql app.db {
			delete from ContainerManifest where repo_id == repo.id && reference == first.digest
		}!
		assert app.find_container_manifest(repo.id, repo.name, first.digest) != none
		second_bytes := registry_model_image(config_blob, 'second')
		second := app.publish_container_manifest(repo, 1, repo.name, 'latest', registry_image_media_types[0], second_bytes)!
		_, old_bytes := app.pull_container_manifest(repo.id, repo.name, first.digest)!
		assert old_bytes == first_bytes
		_, tagged_bytes := app.pull_container_manifest(repo.id, repo.name, 'latest')!
		assert tagged_bytes == second_bytes
		app.publish_container_manifest(repo, 1, repo.name, 'v2', registry_image_media_types[0], second_bytes)!
		assert app.list_container_tags(repo.id, repo.name) == ['latest', 'v2']
		app.set_container_manifest_protected(repo, 1, second.id, true)!
		alias := app.publish_container_manifest(repo, 1, repo.name, 'stable', registry_image_media_types[0], second_bytes)!
		assert alias.protected
		mut replace_denied := false
		app.publish_container_manifest(repo, 1, repo.name, 'stable', registry_image_media_types[0], first_bytes) or {
			replace_denied = true
			assert err.code() == 403
		}
		assert replace_denied
		mut delete_denied := false
		app.delete_container_manifest_digest(repo, 1, project_access_owner, repo.name, second.digest) or {
			delete_denied = true
			assert err.code() == 403
		}
		assert delete_denied
		app.set_container_manifest_protected(repo, 1, alias.id, false)!
		app.delete_container_manifest_digest(repo, 1, project_access_owner, repo.name, second.digest)!
		assert app.list_container_tags(repo.id, repo.name).len == 0
		assert app.find_container_manifest(repo.id, repo.name, second.digest) == none
		assert app.find_container_manifest(repo.id, repo.name, first.digest) != none
		app.db.close()!
		app.db = connect_db(app.config)!
		_, after_restart := app.pull_container_manifest(repo.id, repo.name, first.digest)!
		assert after_restart == first_bytes
	}
}

fn test_registry_validates_manifests_and_repository_blob_membership() {
	$if sqlite ? {
		root := os.join_path(os.temp_dir(), 'gitly_registry_validation_${os.getpid()}')
		os.rmdir_all(root) or {}
		mut app := registry_model_test_app(root)!
		defer {
			app.db.close() or {}
			os.rmdir_all(root) or {}
		}
		repo := app.find_repo_by_id(1) or { panic('test repository is missing') }
		other := app.find_repo_by_id(2) or { panic('test repository is missing') }
		config_blob := app.upload_container_blob(repo, 1, '{}'.bytes())!
		payload := registry_model_image(config_blob, 'valid')
		assert app.namespace_storage_usage(repo.user_name) == config_blob.size
		mut cross_repo_denied := false
		app.publish_container_manifest(other, 1, other.name, 'latest', registry_image_media_types[0], payload) or {
			cross_repo_denied = true
			assert err is RegistryFailure
			if err is RegistryFailure {
				assert err.kind == 'MANIFEST_BLOB_UNKNOWN'
			}
		}
		assert cross_repo_denied
		assert !app.repo_has_container_blob(other.id, config_blob.oid)
		for invalid in ['not json', '{}', '[]', '{"schemaVersion":1}',
			'{"schemaVersion":2,"config":{},"layers":[]}',
			payload.bytestr().replace('"size":2', '"size":3'),
			payload.bytestr().replace('"size":2', '"size":"2"')] {
			mut rejected := false
			app.publish_container_manifest(repo, 1, repo.name, 'invalid', registry_image_media_types[0], invalid.bytes()) or {
				rejected = true
			}
			assert rejected, invalid
		}
		mut digest_rejected := false
		app.publish_container_manifest(repo, 1, repo.name, 'sha256:${'0'.repeat(64)}', registry_image_media_types[0], payload) or {
			digest_rejected = true
		}
		assert digest_rejected
		assert app.list_container_manifests(repo.id).len == 0
		assert app.find_platform_blob_by_oid(sha256.sum(payload).hex()) == none
		// A rejected final PUT leaves the upload ready for an exact retry.
		upload := app.start_container_upload(repo, 1, project_access_owner)!
		app.append_container_upload(repo, upload.uuid, project_access_owner, 'prefix'.bytes())!
		mut upload_rejected := false
		app.finish_container_upload(repo, upload.uuid, 1, project_access_owner, 'sha256:${'0'.repeat(64)}', '-suffix'.bytes()) or {
			upload_rejected = true
		}
		assert upload_rejected
		remaining := app.find_container_upload(repo.id, upload.uuid) or { panic('upload missing') }
		assert remaining.size == 6
		blob := app.finish_container_upload(repo, upload.uuid, 1, project_access_owner,
			'sha256:${sha256.sum('prefix-suffix'.bytes()).hex()}', '-suffix'.bytes())!
		assert app.load_platform_blob(blob.id)! == 'prefix-suffix'.bytes()
	}
}

fn test_registry_multi_platform_index_children_survive_retention() {
	$if sqlite ? {
		root := os.join_path(os.temp_dir(), 'gitly_registry_index_${os.getpid()}')
		os.rmdir_all(root) or {}
		mut app := registry_model_test_app(root)!
		defer {
			app.db.close() or {}
			os.rmdir_all(root) or {}
		}
		repo := app.find_repo_by_id(1) or { panic('test repository is missing') }
		config_blob := app.upload_container_blob(repo, 1, '{}'.bytes())!
		payload := registry_model_image(config_blob, 'amd64')
		child_digest := 'sha256:${sha256.sum(payload).hex()}'
		child := app.publish_container_manifest(repo, 1, repo.name, child_digest, registry_image_media_types[0], payload)!
		index_payload := '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[{"mediaType":"${child.media_type}","digest":"${child.digest}","size":${payload.len},"platform":{"architecture":"amd64","os":"linux"}}]}'
		index := app.publish_container_manifest(repo, 1, repo.name, 'latest', registry_index_media_types[0], index_payload.bytes())!
		app.set_container_retention(repo, 1, true, 1, 0, true)!
		assert app.apply_container_retention(repo.id)! == 0
		assert app.find_container_manifest(repo.id, repo.name, child.digest) != none
		_, index_bytes := app.pull_container_manifest(repo.id, repo.name, index.digest)!
		assert index_bytes.bytestr() == index_payload
		mut missing_child_rejected := false
		app.publish_container_manifest(repo, 1, repo.name, 'bad-index', registry_index_media_types[0],
			index_payload.replace(child.digest, 'sha256:${'f'.repeat(64)}').bytes()) or {
			missing_child_rejected = true
		}
		assert missing_child_rejected
	}
}
