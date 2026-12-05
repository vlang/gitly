// Copyright (c) 2019-2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import json2 as json
import time

const registry_manifest_size_limit = 4 * 1024 * 1024
const registry_image_media_types = ['application/vnd.oci.image.manifest.v1+json',
	'application/vnd.docker.distribution.manifest.v2+json']
const registry_index_media_types = ['application/vnd.oci.image.index.v1+json',
	'application/vnd.docker.distribution.manifest.list.v2+json']

struct RegistryManifestHeader {
	schema_version int    @[json: 'schemaVersion'; required]
	media_type     string @[json: 'mediaType']
}

struct RegistryDescriptor {
	media_type string @[json: 'mediaType'; required]
	digest     string @[required]
	size       i64    @[required]
	urls       []string
}

struct RegistryImageManifest {
	config RegistryDescriptor   @[required]
	layers []RegistryDescriptor @[required]
}

struct RegistryImageIndex {
	manifests []RegistryDescriptor @[required]
}

struct RegistryManifestReferences {
	config    RegistryDescriptor
	layers    []RegistryDescriptor
	manifests []RegistryDescriptor
	subject   RegistryDescriptor
}

// Validate references before making any uploaded manifest visible. The original
// bytes are stored unchanged; decoding and re-encoding would change its digest.
fn (app &App) validate_registry_manifest(repo_id int, image_name string, media_type string,
	payload []u8) !string {
	if payload.len == 0 || payload.len > registry_manifest_size_limit
		|| i64(payload.len) > app.package_size_limit() {
		return registry_failure(413, 'MANIFEST_INVALID', 'manifest exceeds the configured size limit')
	}
	media := media_type.all_before(';').trim_space().to_lower()
	if media !in registry_image_media_types && media !in registry_index_media_types {
		return registry_failure(415, 'UNSUPPORTED', 'unsupported container manifest media type')
	}
	header := json.decode[RegistryManifestHeader](payload.bytestr(), strict: true) or {
		return registry_failure(400, 'MANIFEST_INVALID', 'manifest must be a valid JSON object')
	}
	if header.schema_version != 2 || (header.media_type != '' && header.media_type != media) {
		return registry_failure(400, 'MANIFEST_INVALID', 'manifest schema version or media type is invalid')
	}
	// Accept only descriptor shapes that the garbage collector can also read,
	// including optional subject descriptors on OCI artifacts.
	container_payload_oids(payload.bytestr()) or {
		return registry_failure(400, 'MANIFEST_INVALID', 'manifest contains an invalid descriptor')
	}
	if media in registry_index_media_types {
		index := json.decode[RegistryImageIndex](payload.bytestr(), strict: true) or {
			return registry_failure(400, 'MANIFEST_INVALID', 'manifest index must contain a manifests array')
		}
		for descriptor in index.manifests {
			validate_registry_descriptor(descriptor)!
			child := app.find_container_manifest(repo_id, image_name, descriptor.digest) or {
				return registry_failure(400, 'MANIFEST_BLOB_UNKNOWN', 'referenced manifest is not present in this repository')
			}
			blob := app.find_platform_blob_by_oid(descriptor.digest[7..]) or {
				return registry_failure(400, 'MANIFEST_BLOB_UNKNOWN', 'referenced manifest content is missing')
			}
			if blob.size != descriptor.size || child.media_type != descriptor.media_type {
				return registry_failure(400, 'MANIFEST_INVALID', 'referenced manifest size or media type does not match')
			}
		}
	} else {
		manifest := json.decode[RegistryImageManifest](payload.bytestr(), strict: true) or {
			return registry_failure(400, 'MANIFEST_INVALID', 'image manifest must contain config and layers')
		}
		app.validate_registry_blob_descriptor(repo_id, manifest.config, false)!
		for descriptor in manifest.layers {
			// Foreign layers may be intentionally omitted by the publishing client.
			// Gitly never fetches their URLs; the image client controls retrieval.
			foreign := descriptor.media_type in [
				'application/vnd.docker.image.rootfs.foreign.diff.tar.gzip',
				'application/vnd.oci.image.layer.nondistributable.v1.tar',
				'application/vnd.oci.image.layer.nondistributable.v1.tar+gzip',
				'application/vnd.oci.image.layer.nondistributable.v1.tar+zstd',
			]
			app.validate_registry_blob_descriptor(repo_id, descriptor, foreign && descriptor.urls.len > 0)!
		}
	}
	return media
}

fn validate_registry_descriptor(descriptor RegistryDescriptor) ! {
	if !registry_valid_digest(descriptor.digest) || descriptor.size < 0
		|| descriptor.media_type == '' || descriptor.media_type.len > 255
		|| descriptor.media_type.contains_any('\r\n') {
		return registry_failure(400, 'MANIFEST_INVALID', 'invalid manifest descriptor')
	}
}

fn (app &App) validate_registry_blob_descriptor(repo_id int, descriptor RegistryDescriptor,
	allow_external bool) ! {
	validate_registry_descriptor(descriptor)!
	if !app.repo_has_container_blob(repo_id, descriptor.digest) {
		if allow_external {
			return
		}
		return registry_failure(400, 'MANIFEST_BLOB_UNKNOWN', 'referenced blob is not present in this repository')
	}
	blob := app.find_platform_blob_by_oid(descriptor.digest[7..]) or {
		return registry_failure(400, 'MANIFEST_BLOB_UNKNOWN', 'referenced blob is missing')
	}
	if blob.size != descriptor.size {
		return registry_failure(400, 'MANIFEST_INVALID', 'referenced blob size does not match')
	}
}

// Keep an immutable digest record alongside mutable tags. A tag replacement must
// not make a previously returned digest disappear, including for legacy rows.
fn (mut app App) save_container_manifest_record(manifest ContainerManifest) !int {
	columns := ['repo_id', 'image_name', 'reference', 'digest', 'media_type', 'blob_id', 'created_by',
		'created_at', 'pulled_at', 'pull_count', 'protected', 'is_deleted']
	values := [manifest.repo_id.str(), manifest.image_name, manifest.reference, manifest.digest,
		manifest.media_type, manifest.blob_id.str(), manifest.created_by.str(),
		manifest.created_at.str(), manifest.pulled_at.str(), manifest.pull_count.str(),
		db_bool_value(manifest.protected), db_bool_value(false)]
	mut placeholders := []string{cap: columns.len}
	for i in 0 .. columns.len {
		placeholders << db_parameter_marker(i)
	}
	table := sql_table('ContainerManifest')
	// The conflict predicate makes tag protection effective at the actual write,
	// rather than only at an earlier check in another request.
	query := 'insert into ${table} (${columns.map(sql_table(it)).join(', ')}) values (${placeholders.join(', ')}) ' +
		'on conflict (repo_id, image_name, reference) do update set ' +
		'digest = excluded.digest, media_type = excluded.media_type, blob_id = excluded.blob_id, ' +
		'created_by = excluded.created_by, created_at = excluded.created_at, ' +
		'protected = (${table}.protected or excluded.protected), is_deleted = excluded.is_deleted ' +
		'where ${table}.protected = false or ${table}.digest = excluded.digest returning id'
	rows := db_exec_param_values(mut app.db, query, values)!
	if rows.len != 1 || rows[0].len != 1 {
		return registry_failure(403, 'DENIED', 'protected container manifest cannot be replaced')
	}
	return rows[0][0].int()
}

fn (mut app App) preserve_container_digest(manifest ContainerManifest) ! {
	if manifest.reference == manifest.digest {
		return
	}
	// Existing content-addressed rows retain their original publication time.
	rows := sql app.db {
		select from ContainerManifest where repo_id == manifest.repo_id
		&& image_name == manifest.image_name && reference == manifest.digest && is_deleted == false
		limit 1
	}!
	if rows.len == 0 {
		app.save_container_manifest_record(ContainerManifest{
			...manifest
			reference: manifest.digest
		})!
	}
}

fn (app &App) list_container_tags(repo_id int, image_name string) []string {
	rows := sql app.db {
		select from ContainerManifest where repo_id == repo_id && image_name == image_name
		&& is_deleted == false
	} or { return []string{} }
	mut tags := rows.filter(registry_valid_tag(it.reference)).map(it.reference)
	tags.sort()
	return tags
}

fn (mut app App) delete_container_manifest_digest(repo Repo, _actor_id int, access_level int,
	image_name string, digest string) ! {
	if access_level < project_access_maintainer {
		return registry_failure(403, 'DENIED', 'Maintainer access is required to delete manifests')
	}
	if !registry_valid_digest(digest) {
		return registry_failure(400, 'DIGEST_INVALID', 'a sha256 manifest digest is required')
	}
	manifests := sql app.db {
		select from ContainerManifest where repo_id == repo.id && image_name == image_name
		&& digest == digest && is_deleted == false
	}!
	if manifests.len == 0 {
		return registry_failure(404, 'MANIFEST_UNKNOWN', 'container manifest not found')
	}
	if manifests.any(it.protected) {
		return registry_failure(403, 'DENIED', 'protected container manifest cannot be deleted')
	}
	deleted := true
	sql app.db {
		update ContainerManifest set is_deleted = deleted where repo_id == repo.id
		&& image_name == image_name && digest == digest && protected == false
	}!
}

// Index children must survive automatic cleanup for as long as a live index
// references them. Retaining an extra child until the next cleanup is safe.
fn (app &App) referenced_container_manifests(repo_id int) !map[string]bool {
	rows := sql app.db {
		select from ContainerManifest where repo_id == repo_id && is_deleted == false
	}!
	mut referenced := map[string]bool{}
	for row in rows {
		if row.media_type !in registry_index_media_types {
			continue
		}
		payload := app.load_platform_blob(row.blob_id)!
		index := json.decode[RegistryImageIndex](payload.bytestr(), strict: true)!
		for descriptor in index.manifests {
			referenced['${row.image_name}/${descriptor.digest}'] = true
		}
	}
	return referenced
}

fn container_payload_oids(payload string) ![]string {
	// JSON escapes are legal in a descriptor digest. Scanning the raw payload
	// for the literal text "sha256:" can otherwise collect a live layer.
	references := json.decode[RegistryManifestReferences](payload, strict: true)!
	mut descriptors := references.layers.clone()
	descriptors << references.manifests
	if references.config.digest != '' {
		descriptors << references.config
	}
	if references.subject.digest != '' {
		descriptors << references.subject
	}
	mut result := []string{}
	for descriptor in descriptors {
		validate_registry_descriptor(descriptor)!
		oid := descriptor.digest[7..]
		if oid !in result {
			result << oid
		}
	}
	return result
}

fn new_container_manifest_record(repo Repo, actor_id int, image_name string, reference string,
	media_type string, blob PlatformBlob) ContainerManifest {
	return ContainerManifest{
		repo_id:    repo.id
		image_name: image_name
		reference:  reference
		digest:     'sha256:${blob.oid}'
		media_type: media_type
		blob_id:    blob.id
		created_by: actor_id
		created_at: int(time.now().unix())
	}
}
