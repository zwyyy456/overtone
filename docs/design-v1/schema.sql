-- Unified Music: v1 reference schema, revision 1.0, 2026-11-30.
-- 17 ordinary tables + 1 FTS5 virtual table (FTS shadow tables excluded).
-- This is a migration reference, not a complete application implementation.
-- Configure foreign_keys and synchronous on EVERY GRDB connection.
PRAGMA foreign_keys = ON;
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA busy_timeout = 5000;

BEGIN;

-- Synced logical configuration. No password, token, bookmark or signed URL.
CREATE TABLE source_instance (
    id INTEGER PRIMARY KEY,
    public_uuid TEXT NOT NULL UNIQUE,
    provider_kind TEXT NOT NULL CHECK(provider_kind IN ('local','webdav','plex','apple_music')),
    display_name TEXT NOT NULL,
    logical_identity_json TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(logical_identity_json)),
    logical_config_json TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(logical_config_json)),
    field_versions_json TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(field_versions_json)),
    is_deleted INTEGER NOT NULL DEFAULT 0 CHECK(is_deleted IN (0,1)),
    deleted_version_json TEXT CHECK(deleted_version_json IS NULL OR json_valid(deleted_version_json)),
    updated_at_ms INTEGER NOT NULL DEFAULT 0
);

-- Device-only authorization and connection. Keychain contains actual secrets.
CREATE TABLE source_binding (
    source_instance_id INTEGER PRIMARY KEY REFERENCES source_instance(id) ON DELETE CASCADE,
    endpoint_override TEXT,
    credential_lookup_key TEXT,
    bookmark_data BLOB,
    binding_state TEXT NOT NULL DEFAULT 'needs_authorization'
        CHECK(binding_state IN ('needs_authorization','ready','offline','disabled','permission_lost')),
    account_scope_hint TEXT,
    last_error_code TEXT,
    last_verified_at_ms INTEGER,
    local_config_json TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(local_config_json))
);

-- Device-local grouping only: never used as a cross-device song reference.
CREATE TABLE logical_track (
    id INTEGER PRIMARY KEY,
    public_uuid TEXT NOT NULL UNIQUE,
    match_key TEXT,
    grouping_kind TEXT NOT NULL DEFAULT 'independent'
        CHECK(grouping_kind IN ('independent','confirmed')),
    created_at_ms INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX logical_track_match ON logical_track(match_key);

CREATE TABLE scan_scope (
    id INTEGER PRIMARY KEY,
    source_instance_id INTEGER NOT NULL REFERENCES source_instance(id) ON DELETE CASCADE,
    scope_key TEXT NOT NULL,
    committed_generation INTEGER NOT NULL DEFAULT 0 CHECK(committed_generation >= 0),
    committed_cursor BLOB,
    last_full_success_at_ms INTEGER,
    UNIQUE(source_instance_id, scope_key)
);

CREATE TABLE scan_run (
    id INTEGER PRIMARY KEY,
    public_uuid TEXT NOT NULL UNIQUE,
    scope_id INTEGER NOT NULL REFERENCES scan_scope(id) ON DELETE CASCADE,
    generation INTEGER NOT NULL CHECK(generation > 0),
    scan_mode TEXT NOT NULL CHECK(scan_mode IN ('full','delta')),
    state TEXT NOT NULL CHECK(state IN ('running','completed','failed','cancelled')),
    resume_cursor BLOB,
    started_at_ms INTEGER NOT NULL,
    finished_at_ms INTEGER,
    observed_count INTEGER NOT NULL DEFAULT 0 CHECK(observed_count >= 0),
    error_code TEXT,
    UNIQUE(scope_id, generation)
);
CREATE UNIQUE INDEX scan_one_running_per_scope ON scan_run(scope_id) WHERE state = 'running';

-- Each provider item retains its own metadata and identity, even when grouped.
CREATE TABLE source_track (
    id INTEGER PRIMARY KEY,
    public_uuid TEXT NOT NULL UNIQUE,
    source_instance_id INTEGER NOT NULL REFERENCES source_instance(id) ON DELETE CASCADE,
    remote_namespace TEXT NOT NULL,
    remote_id TEXT NOT NULL,
    logical_track_id INTEGER NOT NULL REFERENCES logical_track(id) ON DELETE RESTRICT,
    scan_scope_id INTEGER REFERENCES scan_scope(id) ON DELETE SET NULL,
    last_seen_generation INTEGER NOT NULL DEFAULT 0 CHECK(last_seen_generation >= 0),
    availability TEXT NOT NULL DEFAULT 'available'
        CHECK(availability IN ('available','offline','suspected_missing','missing','permission_lost')),
    missing_full_scans INTEGER NOT NULL DEFAULT 0 CHECK(missing_full_scans >= 0),
    source_metadata_json TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(source_metadata_json)),
    enrichment_json TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(enrichment_json)),
    provider_payload_json TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(provider_payload_json)),
    effective_title TEXT NOT NULL,
    effective_artist TEXT NOT NULL DEFAULT '',
    effective_album TEXT NOT NULL DEFAULT '',
    artist_group_key TEXT,
    album_group_key TEXT,
    sort_title TEXT NOT NULL DEFAULT '',
    duration_ms INTEGER CHECK(duration_ms IS NULL OR duration_ms >= 0),
    disc_number INTEGER CHECK(disc_number IS NULL OR disc_number >= 0),
    track_number INTEGER CHECK(track_number IS NULL OR track_number >= 0),
    metadata_version INTEGER NOT NULL DEFAULT 1 CHECK(metadata_version > 0),
    indexed_version INTEGER NOT NULL DEFAULT 0 CHECK(indexed_version >= 0),
    analyzer_version INTEGER NOT NULL DEFAULT 0 CHECK(analyzer_version >= 0),
    probe_after_ms INTEGER,
    updated_at_ms INTEGER NOT NULL DEFAULT 0,
    UNIQUE(source_instance_id, remote_namespace, remote_id)
);
CREATE INDEX source_track_logical ON source_track(logical_track_id);
CREATE INDEX source_track_scope_seen ON source_track(scan_scope_id, last_seen_generation);
CREATE INDEX source_track_title ON source_track(sort_title, id);
CREATE INDEX source_track_album ON source_track(source_instance_id, album_group_key, disc_number, track_number, id);
CREATE INDEX source_track_artist ON source_track(source_instance_id, artist_group_key, id);

-- Immutable byte identity; analysis metadata may be refreshed independently.
-- Apple Music DRM items need no native asset_revision record.
CREATE TABLE asset_revision (
    id INTEGER PRIMARY KEY,
    public_uuid TEXT NOT NULL UNIQUE,
    source_track_id INTEGER NOT NULL REFERENCES source_track(id) ON DELETE CASCADE,
    representation_key TEXT NOT NULL,
    revision_key TEXT NOT NULL,
    revision_trust TEXT NOT NULL CHECK(revision_trust IN ('strong','weak','session')),
    transport_kind TEXT NOT NULL CHECK(transport_kind IN ('file','byte_range','packet_stream')),
    locator_json TEXT NOT NULL CHECK(json_valid(locator_json)),
    etag TEXT,
    etag_is_weak INTEGER NOT NULL DEFAULT 0 CHECK(etag_is_weak IN (0,1)),
    last_modified TEXT,
    expected_length INTEGER CHECK(expected_length IS NULL OR expected_length >= 0),
    container TEXT,
    codec TEXT,
    sample_rate_hz INTEGER CHECK(sample_rate_hz IS NULL OR sample_rate_hz > 0),
    bit_depth INTEGER CHECK(bit_depth IS NULL OR bit_depth > 0),
    channels INTEGER CHECK(channels IS NULL OR channels > 0),
    is_lossless INTEGER CHECK(is_lossless IS NULL OR is_lossless IN (0,1)),
    loudness_json TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(loudness_json)),
    is_current INTEGER NOT NULL DEFAULT 1 CHECK(is_current IN (0,1)),
    verified_at_ms INTEGER,
    UNIQUE(source_track_id, representation_key, revision_key)
);
CREATE UNIQUE INDEX asset_one_current_representation
    ON asset_revision(source_track_id, representation_key) WHERE is_current = 1;

-- Synced user-owned reference. resolved_source_track_id is a device-only cache.
-- public_uuid is derived deterministically from the canonical SourceItemRef.
-- No FK to source_instance: cloud records can arrive before source configuration.
CREATE TABLE user_asset (
    id INTEGER PRIMARY KEY,
    public_uuid TEXT NOT NULL UNIQUE,
    source_public_uuid TEXT NOT NULL,
    remote_namespace TEXT NOT NULL,
    remote_id TEXT NOT NULL,
    resolved_source_track_id INTEGER REFERENCES source_track(id) ON DELETE SET NULL,
    display_snapshot_json TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(display_snapshot_json)),
    favorite INTEGER NOT NULL DEFAULT 0 CHECK(favorite IN (0,1)),
    rating INTEGER CHECK(rating IS NULL OR rating BETWEEN 1 AND 5),
    user_overrides_json TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(user_overrides_json)),
    field_versions_json TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(field_versions_json)),
    is_deleted INTEGER NOT NULL DEFAULT 0 CHECK(is_deleted IN (0,1)),
    deleted_version_json TEXT CHECK(deleted_version_json IS NULL OR json_valid(deleted_version_json)),
    updated_at_ms INTEGER NOT NULL DEFAULT 0,
    UNIQUE(source_public_uuid, remote_namespace, remote_id)
);
CREATE INDEX user_asset_binding ON user_asset(resolved_source_track_id);
CREATE INDEX user_asset_favorite ON user_asset(favorite, id) WHERE is_deleted = 0;

CREATE TRIGGER user_asset_binding_insert BEFORE INSERT ON user_asset
WHEN NEW.resolved_source_track_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM source_track st JOIN source_instance si ON si.id = st.source_instance_id
    WHERE st.id = NEW.resolved_source_track_id AND si.public_uuid = NEW.source_public_uuid
      AND st.remote_namespace = NEW.remote_namespace AND st.remote_id = NEW.remote_id
)
BEGIN SELECT RAISE(ABORT, 'source reference does not match local binding'); END;
CREATE TRIGGER user_asset_binding_update BEFORE UPDATE OF resolved_source_track_id, source_public_uuid, remote_namespace, remote_id ON user_asset
WHEN NEW.resolved_source_track_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM source_track st JOIN source_instance si ON si.id = st.source_instance_id
    WHERE st.id = NEW.resolved_source_track_id AND si.public_uuid = NEW.source_public_uuid
      AND st.remote_namespace = NEW.remote_namespace AND st.remote_id = NEW.remote_id
)
BEGIN SELECT RAISE(ABORT, 'source reference does not match local binding'); END;

CREATE TABLE playlist (
    id INTEGER PRIMARY KEY,
    public_uuid TEXT NOT NULL UNIQUE,
    title TEXT NOT NULL,
    description TEXT NOT NULL DEFAULT '',
    is_placeholder INTEGER NOT NULL DEFAULT 0 CHECK(is_placeholder IN (0,1)),
    field_versions_json TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(field_versions_json)),
    is_deleted INTEGER NOT NULL DEFAULT 0 CHECK(is_deleted IN (0,1)),
    deleted_version_json TEXT CHECK(deleted_version_json IS NULL OR json_valid(deleted_version_json)),
    updated_at_ms INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE playlist_item (
    id INTEGER PRIMARY KEY,
    public_uuid TEXT NOT NULL UNIQUE,
    playlist_id INTEGER NOT NULL REFERENCES playlist(id) ON DELETE RESTRICT,
    user_asset_id INTEGER NOT NULL REFERENCES user_asset(id) ON DELETE RESTRICT,
    display_snapshot_json TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(display_snapshot_json)),
    order_key TEXT NOT NULL COLLATE BINARY,
    move_version_json TEXT NOT NULL CHECK(json_valid(move_version_json)),
    is_deleted INTEGER NOT NULL DEFAULT 0 CHECK(is_deleted IN (0,1)),
    deleted_version_json TEXT CHECK(deleted_version_json IS NULL OR json_valid(deleted_version_json)),
    updated_at_ms INTEGER NOT NULL DEFAULT 0
);
-- Both duplicate songs and identical concurrent order keys are allowed.
CREATE INDEX playlist_item_order ON playlist_item(playlist_id, is_deleted, order_key, public_uuid);
CREATE INDEX playlist_item_asset ON playlist_item(user_asset_id);

CREATE TABLE media_cache (
    id INTEGER PRIMARY KEY,
    asset_revision_id INTEGER NOT NULL UNIQUE REFERENCES asset_revision(id) ON DELETE CASCADE,
    state TEXT NOT NULL DEFAULT 'empty'
        CHECK(state IN ('empty','filling','verifying','ready','stale','failed','evicting')),
    working_relative_path TEXT NOT NULL,
    complete_relative_path TEXT,
    expected_length INTEGER CHECK(expected_length IS NULL OR expected_length >= 0),
    downloaded_bytes INTEGER NOT NULL DEFAULT 0 CHECK(downloaded_bytes >= 0),
    is_pinned INTEGER NOT NULL DEFAULT 0 CHECK(is_pinned IN (0,1)),
    content_verified INTEGER NOT NULL DEFAULT 0 CHECK(content_verified IN (0,1)),
    checksum_sha256 TEXT,
    last_access_at_ms INTEGER NOT NULL DEFAULT 0,
    error_code TEXT
);
CREATE INDEX media_cache_eviction ON media_cache(is_pinned, state, last_access_at_ms);

-- Half-open ranges [start_offset, end_offset) in one versioned sparse file.
-- Ready ranges are disjoint; holes are NEVER treated as readable zero bytes.
CREATE TABLE cache_extent (
    id INTEGER PRIMARY KEY,
    cache_id INTEGER NOT NULL REFERENCES media_cache(id) ON DELETE CASCADE,
    start_offset INTEGER NOT NULL CHECK(start_offset >= 0),
    end_offset INTEGER NOT NULL CHECK(end_offset > start_offset),
    state TEXT NOT NULL CHECK(state IN ('writing','ready')),
    checksum_sha256 TEXT,
    UNIQUE(cache_id, start_offset)
);
CREATE INDEX cache_extent_coverage ON cache_extent(cache_id, state, start_offset, end_offset);
CREATE TRIGGER cache_extent_disjoint_insert BEFORE INSERT ON cache_extent
WHEN NEW.state = 'ready' AND EXISTS (
    SELECT 1 FROM cache_extent e WHERE e.cache_id = NEW.cache_id AND e.state = 'ready'
      AND e.start_offset < NEW.end_offset AND e.end_offset > NEW.start_offset
)
BEGIN SELECT RAISE(ABORT, 'overlapping ready extents'); END;
CREATE TRIGGER cache_extent_disjoint_update BEFORE UPDATE OF state, start_offset, end_offset, cache_id ON cache_extent
WHEN NEW.state = 'ready' AND EXISTS (
    SELECT 1 FROM cache_extent e WHERE e.cache_id = NEW.cache_id AND e.id <> OLD.id AND e.state = 'ready'
      AND e.start_offset < NEW.end_offset AND e.end_offset > NEW.start_offset
)
BEGIN SELECT RAISE(ABORT, 'overlapping ready extents'); END;
CREATE TRIGGER media_cache_ready_guard BEFORE UPDATE OF state, expected_length, complete_relative_path, content_verified ON media_cache
WHEN NEW.state = 'ready' AND (
    NEW.expected_length IS NULL OR NEW.expected_length <= 0 OR NEW.complete_relative_path IS NULL
    OR NEW.content_verified <> 1
    OR COALESCE((SELECT MIN(start_offset) FROM cache_extent WHERE cache_id = NEW.id AND state = 'ready'), -1) <> 0
    OR COALESCE((SELECT MAX(end_offset) FROM cache_extent WHERE cache_id = NEW.id AND state = 'ready'), -1) <> NEW.expected_length
    OR COALESCE((SELECT SUM(end_offset-start_offset) FROM cache_extent WHERE cache_id = NEW.id AND state = 'ready'), -1) <> NEW.expected_length
)
BEGIN SELECT RAISE(ABORT, 'cache cannot be ready without verified complete coverage'); END;
CREATE TRIGGER media_cache_no_direct_ready BEFORE INSERT ON media_cache
WHEN NEW.state = 'ready'
BEGIN SELECT RAISE(ABORT, 'insert cache before validating its extents'); END;
CREATE TRIGGER cache_extent_ready_immutable_insert BEFORE INSERT ON cache_extent
WHEN EXISTS (SELECT 1 FROM media_cache WHERE id = NEW.cache_id AND state = 'ready')
BEGIN SELECT RAISE(ABORT, 'ready cache manifest is immutable'); END;
CREATE TRIGGER cache_extent_ready_immutable_update BEFORE UPDATE ON cache_extent
WHEN EXISTS (SELECT 1 FROM media_cache WHERE id IN (OLD.cache_id, NEW.cache_id) AND state = 'ready')
BEGIN SELECT RAISE(ABORT, 'ready cache manifest is immutable'); END;
CREATE TRIGGER cache_extent_ready_immutable_delete BEFORE DELETE ON cache_extent
WHEN EXISTS (SELECT 1 FROM media_cache WHERE id = OLD.cache_id AND state = 'ready')
BEGIN SELECT RAISE(ABORT, 'mark cache evicting or stale before changing its manifest'); END;

CREATE TABLE search_document (
    id INTEGER PRIMARY KEY,
    source_track_id INTEGER NOT NULL UNIQUE REFERENCES source_track(id) ON DELETE CASCADE,
    source_track_uuid TEXT NOT NULL,
    metadata_version INTEGER NOT NULL CHECK(metadata_version > 0),
    analyzer_version INTEGER NOT NULL CHECK(analyzer_version >= 0),
    title TEXT NOT NULL,
    artist TEXT NOT NULL DEFAULT '',
    album TEXT NOT NULL DEFAULT '',
    han_terms TEXT NOT NULL DEFAULT '',
    pinyin_terms TEXT NOT NULL DEFAULT '',
    initials TEXT NOT NULL DEFAULT '',
    aliases TEXT NOT NULL DEFAULT ''
);
CREATE VIRTUAL TABLE search_fts USING fts5(
    title, artist, album, han_terms, pinyin_terms, initials, aliases,
    content='search_document', content_rowid='id',
    tokenize='unicode61 remove_diacritics 2', prefix='2 3'
);
CREATE TRIGGER search_document_ai AFTER INSERT ON search_document BEGIN
    INSERT INTO search_fts(rowid,title,artist,album,han_terms,pinyin_terms,initials,aliases)
    VALUES(new.id,new.title,new.artist,new.album,new.han_terms,new.pinyin_terms,new.initials,new.aliases);
END;
CREATE TRIGGER search_document_ad AFTER DELETE ON search_document BEGIN
    INSERT INTO search_fts(search_fts,rowid,title,artist,album,han_terms,pinyin_terms,initials,aliases)
    VALUES('delete',old.id,old.title,old.artist,old.album,old.han_terms,old.pinyin_terms,old.initials,old.aliases);
END;
CREATE TRIGGER search_document_au AFTER UPDATE ON search_document BEGIN
    INSERT INTO search_fts(search_fts,rowid,title,artist,album,han_terms,pinyin_terms,initials,aliases)
    VALUES('delete',old.id,old.title,old.artist,old.album,old.han_terms,old.pinyin_terms,old.initials,old.aliases);
    INSERT INTO search_fts(rowid,title,artist,album,han_terms,pinyin_terms,initials,aliases)
    VALUES(new.id,new.title,new.artist,new.album,new.han_terms,new.pinyin_terms,new.initials,new.aliases);
END;

-- Only the four listed record types enter CloudKit. App updates this row in the
-- SAME transaction as a user edit. CloudKit engine serialization is not enough.
CREATE TABLE cloud_record_state (
    record_type TEXT NOT NULL CHECK(record_type IN ('source','user_asset','playlist','playlist_item')),
    public_uuid TEXT NOT NULL,
    local_revision INTEGER NOT NULL DEFAULT 0 CHECK(local_revision >= 0),
    acknowledged_revision INTEGER NOT NULL DEFAULT 0 CHECK(acknowledged_revision >= 0),
    inflight_revision INTEGER CHECK(inflight_revision IS NULL OR inflight_revision >= 0),
    system_fields BLOB,
    retry_after_ms INTEGER,
    last_error_code TEXT,
    PRIMARY KEY(record_type, public_uuid),
    CHECK(acknowledged_revision <= local_revision)
);
CREATE INDEX cloud_dirty ON cloud_record_state(local_revision, acknowledged_revision)
    WHERE local_revision > acknowledged_revision;

-- Scoped opaque values: CKSyncEngine serialization, Lamport counter, queue
-- snapshot, preference version. A separate database is used per LibrarySpace.
CREATE TABLE local_state (
    scope TEXT NOT NULL,
    state_key TEXT NOT NULL,
    value BLOB NOT NULL,
    updated_at_ms INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(scope, state_key)
);

-- Bounded persistent jobs; no serialized closures or general workflow engine.
CREATE TABLE work_item (
    id INTEGER PRIMARY KEY,
    job_key TEXT NOT NULL UNIQUE,
    operation TEXT NOT NULL CHECK(operation IN ('probe','enrich','lyrics','waveform','artwork','search')),
    target_uuid TEXT NOT NULL,
    target_revision TEXT NOT NULL,
    priority INTEGER NOT NULL DEFAULT 0,
    state TEXT NOT NULL DEFAULT 'pending' CHECK(state IN ('pending','running','succeeded','failed','cancelled')),
    payload_json TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(payload_json)),
    attempts INTEGER NOT NULL DEFAULT 0 CHECK(attempts >= 0),
    not_before_ms INTEGER NOT NULL DEFAULT 0,
    lease_until_ms INTEGER,
    last_error_code TEXT
);
CREATE INDEX work_item_ready ON work_item(state, not_before_ms, priority DESC, id);

-- Artwork, thumbnail, palette, lyrics and waveform are versioned derived data.
-- Large image/audio-derived payloads stay in files, not in the primary DB.
CREATE TABLE derived_asset (
    id INTEGER PRIMARY KEY,
    owner_key TEXT NOT NULL,
    owner_revision TEXT NOT NULL,
    kind TEXT NOT NULL CHECK(kind IN ('artwork','thumbnail','palette','lyrics','waveform')),
    variant_key TEXT NOT NULL DEFAULT '',
    algorithm_version INTEGER NOT NULL DEFAULT 1 CHECK(algorithm_version > 0),
    state TEXT NOT NULL CHECK(state IN ('pending','ready','unavailable','failed')),
    content_hash TEXT,
    relative_path TEXT,
    payload_json TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(payload_json)),
    size_bytes INTEGER CHECK(size_bytes IS NULL OR size_bytes >= 0),
    width_px INTEGER CHECK(width_px IS NULL OR width_px > 0),
    height_px INTEGER CHECK(height_px IS NULL OR height_px > 0),
    retry_after_ms INTEGER,
    last_access_at_ms INTEGER NOT NULL DEFAULT 0,
    UNIQUE(owner_key, owner_revision, kind, variant_key, algorithm_version)
);
CREATE INDEX derived_asset_hash ON derived_asset(content_hash);
CREATE INDEX derived_asset_eviction ON derived_asset(state, last_access_at_ms);

-- Needed when adapting this migration to pre-existing search_document rows.
INSERT INTO search_fts(search_fts) VALUES('rebuild');
PRAGMA user_version = 1;
COMMIT;
