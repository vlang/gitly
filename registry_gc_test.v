module main

import config
import os

fn registry_gc_fixture(label string) !(&App, string, Repo) {
	root := os.join_path(os.temp_dir(), 'gitly_registry_gc_${label}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root)!
	conf := config.Config{
		repo_storage_path:   os.join_path(root, 'repos')
		object_storage_path: os.join_path(root, 'objects')
		sqlite:              config.SqliteConfig{ path: os.join_path(root, 'registry.sqlite') }
	}
	mut app := &App{ db: connect_db(conf)!, config: conf }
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
	repo := app.find_repo_by_id(1) or { return error('test repository missing') }
	return app, root, repo
}

fn registry_gc_cleanup(mut app App, root string) {
	app.db.close() or {}
	os.rmdir_all(root) or {}
}

fn registry_gc_age_objects(mut app App) ! {
	age := 1
	sql app.db {
		update PlatformBlob set created_at = age where id > 0
	}!
	sql app.db {
		update ContainerBlobLink set created_at = age where id > 0
	}!
}

fn registry_gc_image(config_blob PlatformBlob, layer PlatformBlob) []u8 {
	// These escapes decode to valid digests, but the raw manifest contains no
	// literal "sha256:" strings. Content must remain byte-for-byte unchanged.
	return ('{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json",' +
		'"config":{"mediaType":"application/vnd.oci.image.config.v1+json",' +
		'"digest":"sha256\\u003a${config_blob.oid}","size":${config_blob.size}},' +
		'"layers":[{"mediaType":"application/vnd.oci.image.layer.v1.tar",' +
		'"digest":"\\u0073ha256:${layer.oid}","size":${layer.size}}]}').bytes()
}

fn registry_gc_index_fixture(mut app App, repo Repo) !(ContainerManifest, ContainerManifest, []u8) {
	config_blob := app.upload_container_blob(repo, 1, '{}'.bytes())!
	layer := app.upload_container_blob(repo, 1, 'layer-content'.bytes())!
	payload := registry_gc_image(config_blob, layer)
	child := app.publish_container_manifest(repo, 1, repo.name, 'child',
		registry_image_media_types[0], payload)!
	escaped_child := child.digest.replace('sha256:', 'sha256\\u003a')
	index_payload := ('{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json",' +
		'"manifests":[{"mediaType":"${child.media_type}","digest":"${escaped_child}",' +
		'"size":${payload.len},"platform":{"os":"linux","architecture":"amd64"}}]}').bytes()
	index := app.publish_container_manifest(repo, 1, repo.name, 'latest',
		registry_index_media_types[0], index_payload)!
	return child, index, index_payload
}

fn registry_gc_expect_no_deletions_on_failure(mut app App, repo Repo) ! {
	blobs_before := sql app.db { select count from PlatformBlob }!
	links_before := sql app.db { select count from ContainerBlobLink }!
	manifests_before := sql app.db {
		select count from ContainerManifest where is_deleted == false
	}!
	mut gc_rejected := false
	app.prune_unreferenced_platform_blobs() or { gc_rejected = true }
	assert gc_rejected
	assert sql app.db { select count from PlatformBlob }! == blobs_before
	assert sql app.db { select count from ContainerBlobLink }! == links_before
	app.set_container_retention(repo, 1, true, 1, 0, true)!
	mut retention_rejected := false
	app.apply_container_retention(repo.id) or { retention_rejected = true }
	assert retention_rejected
	assert sql app.db {
		select count from ContainerManifest where is_deleted == false
	}! == manifests_before
}

fn test_registry_gc_preserves_json_escaped_config_layers_and_index_references() {
	$if sqlite ? {
		mut app, root, repo := registry_gc_fixture('escaped')!
		defer { registry_gc_cleanup(mut app, root) }
		child, index, index_payload := registry_gc_index_fixture(mut app, repo)!
		_, child_payload := app.pull_container_manifest(repo.id, repo.name, child.digest)!
		assert !child_payload.bytestr().contains('sha256:')
		layer_oids := container_payload_oids(child_payload.bytestr())!
		assert layer_oids.len == 2
		assert container_payload_oids(index_payload.bytestr())! == [child.digest[7..]]
		registry_gc_age_objects(mut app)!
		assert app.prune_unreferenced_platform_blobs()! == 0
		for oid in layer_oids {
			assert app.repo_has_container_blob(repo.id, oid)
			blob := app.find_platform_blob_by_oid(oid) or { panic('live layer was collected') }
			assert app.load_platform_blob(blob.id)!.len > 0
		}
		_, pulled_index := app.pull_container_manifest(repo.id, repo.name, index.digest)!
		assert pulled_index == index_payload
		app.set_container_retention(repo, 1, true, 1, 0, true)!
		assert app.apply_container_retention(repo.id)! == 0
		assert app.find_container_manifest(repo.id, repo.name, child.digest) != none
	}
}

fn test_registry_cleanup_aborts_when_live_manifest_is_unreadable() {
	$if sqlite ? {
		mut app, root, repo := registry_gc_fixture('unreadable')!
		defer { registry_gc_cleanup(mut app, root) }
		child, index, index_payload := registry_gc_index_fixture(mut app, repo)!
		orphan := app.upload_container_blob(repo, 1, 'unreferenced-but-not-yet-deleted'.bytes())!
		registry_gc_age_objects(mut app)!
		index_blob := app.find_platform_blob_by_oid(index.digest[7..]) or { panic('index blob missing') }
		path := os.join_path(app.object_store_local_root(), index_blob.storage_key)
		os.rm(path)!
		registry_gc_expect_no_deletions_on_failure(mut app, repo)!
		assert app.find_platform_blob_by_oid(orphan.oid) != none
		assert app.find_container_manifest(repo.id, repo.name, child.digest) != none
		// Once the object store is healthy, collection can safely remove the
		// genuine orphan while preserving every referenced image object.
		os.write_file_array(path, index_payload)!
		assert app.prune_unreferenced_platform_blobs()! == 1
		assert app.find_platform_blob_by_oid(orphan.oid) == none
		assert app.find_container_manifest(repo.id, repo.name, child.digest) != none
	}
}

fn test_registry_cleanup_aborts_for_malformed_legacy_manifest() {
	$if sqlite ? {
		mut app, root, repo := registry_gc_fixture('malformed')!
		defer { registry_gc_cleanup(mut app, root) }
		registry_gc_index_fixture(mut app, repo)!
		// Old Gitly accepted arbitrary manifest bytes. Simulate that existing
		// database state without bypassing content-addressed blob integrity.
		invalid := app.upload_container_blob(repo, 1, 'not JSON'.bytes())!
		app.save_container_manifest_record(new_container_manifest_record(repo, 1, repo.name,
			'legacy-index', registry_index_media_types[0], invalid))!
		app.upload_container_blob(repo, 1, 'orphan'.bytes())!
		registry_gc_age_objects(mut app)!
		registry_gc_expect_no_deletions_on_failure(mut app, repo)!
	}
}

fn test_registry_rejects_manifest_references_that_gc_cannot_decode() {
	$if sqlite ? {
		mut app, root, repo := registry_gc_fixture('invalid-reference')!
		defer { registry_gc_cleanup(mut app, root) }
		child, _, index_payload := registry_gc_index_fixture(mut app, repo)!
		_, image_payload := app.pull_container_manifest(repo.id, repo.name, child.digest)!
		image := image_payload.bytestr()
		bad_subject := image[..image.len - 1] +
			',"subject":{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"not-a-digest","size":0}}'
		mut subject_rejected := false
		app.publish_container_manifest(repo, 1, repo.name, 'bad-subject',
			registry_image_media_types[0], bad_subject.bytes()) or {
			subject_rejected = true
			assert err.code() == 400
		}
		assert subject_rejected
		index := index_payload.bytestr()
		bad_shape := index[..index.len - 1] + ',"layers":17}'
		mut shape_rejected := false
		app.publish_container_manifest(repo, 1, repo.name, 'bad-shape',
			registry_index_media_types[0], bad_shape.bytes()) or {
			shape_rejected = true
			assert err.code() == 400
		}
		assert shape_rejected
		assert app.find_container_manifest(repo.id, repo.name, 'bad-subject') == none
		assert app.find_container_manifest(repo.id, repo.name, 'bad-shape') == none
		registry_gc_age_objects(mut app)!
		assert app.prune_unreferenced_platform_blobs()! == 0
	}
}

fn test_registry_quota_allows_same_namespace_blob_reuse() {
	$if sqlite ? {
		mut app, root, repo := registry_gc_fixture('quota')!
		defer { registry_gc_cleanup(mut app, root) }
		other := app.find_repo_by_id(2) or { panic('second repository missing') }
		data := 'one shared base layer'.bytes()
		app.set_namespace_quota(repo.user_name, 0, i64(data.len), 1)!
		original := app.upload_container_blob(repo, 1, data)!
		assert app.namespace_storage_usage(repo.user_name) == i64(data.len)
		reused := app.upload_container_blob(other, 1, data)!
		assert reused.id == original.id
		assert app.repo_has_container_blob(other.id, original.oid)
		assert app.namespace_storage_usage(repo.user_name) == i64(data.len)
		assert app.upload_container_blob(other, 1, data)!.id == original.id
		mut new_bytes_rejected := false
		app.upload_container_blob(other, 1, 'new bytes'.bytes()) or { new_bytes_rejected = true }
		assert new_bytes_rejected
	}
}
