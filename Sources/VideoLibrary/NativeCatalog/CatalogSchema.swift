enum CatalogSchema {
    static let main = """
    CREATE TABLE sources (
        id INTEGER PRIMARY KEY,
        root TEXT NOT NULL UNIQUE
    );
    CREATE TABLE assets (
        id INTEGER PRIMARY KEY,
        sha256 TEXT NOT NULL UNIQUE CHECK (length(sha256) = 64),
        size_bytes INTEGER NOT NULL CHECK (size_bytes > 0)
    );
    CREATE TABLE locations (
        source_id INTEGER NOT NULL REFERENCES sources(id),
        relative_path TEXT NOT NULL,
        search_path TEXT NOT NULL,
        asset_id INTEGER NOT NULL REFERENCES assets(id),
        device INTEGER NOT NULL,
        inode INTEGER NOT NULL,
        modified_ns INTEGER NOT NULL,
        changed_ns INTEGER NOT NULL,
        last_state TEXT NOT NULL CHECK (last_state IN ('present', 'missing', 'unreadable')),
        PRIMARY KEY (source_id, relative_path)
    );
    CREATE INDEX locations_by_asset ON locations(asset_id);
    CREATE TABLE manual_marks (
     id TEXT PRIMARY KEY, asset_id INTEGER NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
     time REAL NOT NULL, label TEXT NOT NULL, updated_ns INTEGER NOT NULL, deleted INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX manual_marks_asset ON manual_marks(asset_id,deleted,time);
    CREATE TABLE manual_tags (name TEXT PRIMARY KEY);
    CREATE TABLE manual_tag_renames (old_name TEXT PRIMARY KEY, new_name TEXT NOT NULL, updated_ns INTEGER NOT NULL);
    CREATE TABLE library_sources (source_id INTEGER PRIMARY KEY REFERENCES sources(id) ON DELETE CASCADE, library_id TEXT NOT NULL, migrated INTEGER NOT NULL DEFAULT 0);
    CREATE TABLE library_marks (source_id INTEGER NOT NULL REFERENCES sources(id) ON DELETE CASCADE, id TEXT NOT NULL, asset_id INTEGER NOT NULL REFERENCES assets(id) ON DELETE CASCADE, time REAL NOT NULL, label TEXT NOT NULL, updated_ns INTEGER NOT NULL, deleted INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(source_id,id));
    CREATE INDEX library_marks_asset ON library_marks(source_id,asset_id,deleted,time);
    CREATE INDEX library_marks_by_asset ON library_marks(asset_id);
    CREATE TABLE library_tags (source_id INTEGER NOT NULL REFERENCES sources(id) ON DELETE CASCADE, name TEXT NOT NULL, updated_ns INTEGER NOT NULL, deleted INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(source_id,name));
    CREATE TABLE library_renames (source_id INTEGER NOT NULL REFERENCES sources(id) ON DELETE CASCADE, old_name TEXT NOT NULL, new_name TEXT NOT NULL, updated_ns INTEGER NOT NULL, PRIMARY KEY(source_id,old_name));
    CREATE TABLE library_legacy_sources (source_id INTEGER PRIMARY KEY REFERENCES sources(id) ON DELETE CASCADE);
    CREATE TABLE library_migration (id INTEGER PRIMARY KEY CHECK(id=1));
    CREATE INDEX locations_by_file ON locations(device,inode);
    CREATE TABLE pending_locations (
            id INTEGER PRIMARY KEY, source_id INTEGER NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
            relative_path TEXT NOT NULL, search_path TEXT NOT NULL, size_bytes INTEGER NOT NULL,
            device INTEGER NOT NULL, inode INTEGER NOT NULL, modified_ns INTEGER NOT NULL, changed_ns INTEGER NOT NULL,
            UNIQUE(source_id,relative_path));
    CREATE TABLE catalog_identity (library_id TEXT PRIMARY KEY);
    CREATE TABLE visual_assets (
        asset_id INTEGER PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE,
        engine TEXT NOT NULL, duration REAL NOT NULL
    );
    CREATE TABLE visual_frames (
        id INTEGER PRIMARY KEY, asset_id INTEGER NOT NULL REFERENCES visual_assets(asset_id) ON DELETE CASCADE,
        time REAL NOT NULL, UNIQUE(asset_id, time)
    );
    CREATE TABLE visual_labels (
        frame_id INTEGER NOT NULL REFERENCES visual_frames(id) ON DELETE CASCADE, label TEXT NOT NULL,
        score REAL NOT NULL, PRIMARY KEY(frame_id, label)
    );
    CREATE INDEX visual_labels_by_label ON visual_labels(label, frame_id);
    CREATE TABLE embedding_assets (
        engine TEXT NOT NULL, asset_id INTEGER NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
        duration REAL NOT NULL, PRIMARY KEY (engine, asset_id)
    );
    CREATE INDEX embedding_assets_by_asset ON embedding_assets(asset_id);
    CREATE TABLE embedding_frames (
        engine TEXT NOT NULL, asset_id INTEGER NOT NULL, time REAL NOT NULL, embedding BLOB NOT NULL,
        PRIMARY KEY (engine, asset_id, time),
        FOREIGN KEY (engine, asset_id) REFERENCES embedding_assets(engine, asset_id) ON DELETE CASCADE
    ) WITHOUT ROWID;
    CREATE TABLE action_assets (
     engine TEXT NOT NULL, action_key TEXT NOT NULL, asset_id INTEGER NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
     duration REAL NOT NULL, PRIMARY KEY(engine, action_key, asset_id)
    );
    CREATE INDEX action_assets_by_asset ON action_assets(asset_id);
    CREATE TABLE action_windows (
     engine TEXT NOT NULL, action_key TEXT NOT NULL, asset_id INTEGER NOT NULL, time REAL NOT NULL,
     status TEXT NOT NULL CHECK(status IN ('match','uncertain')),
     PRIMARY KEY(engine, action_key, asset_id, time),
     FOREIGN KEY(engine, action_key, asset_id) REFERENCES action_assets(engine, action_key, asset_id) ON DELETE CASCADE
    ) WITHOUT ROWID;
    CREATE TABLE backup_file_revisions (
        asset_id INTEGER PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE, revision INTEGER NOT NULL);
    CREATE TABLE backup_root_revisions (
        source_id INTEGER PRIMARY KEY REFERENCES sources(id) ON DELETE CASCADE, revision INTEGER NOT NULL);
    CREATE TABLE backup_scan_checkpoints (
        source_id INTEGER NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
        relative_dir TEXT NOT NULL, file_stamp TEXT NOT NULL, catalog_stamp TEXT NOT NULL,
        PRIMARY KEY(source_id,relative_dir));
    CREATE TRIGGER backup_library_marks_insert AFTER INSERT ON library_marks BEGIN INSERT INTO backup_file_revisions SELECT new.asset_id,1
                        WHERE EXISTS (SELECT 1 FROM assets WHERE id=new.asset_id)
                        ON CONFLICT(asset_id) DO UPDATE SET revision=revision+1;INSERT INTO backup_root_revisions SELECT new.source_id,1
                        WHERE EXISTS (SELECT 1 FROM sources WHERE id=new.source_id)
                        ON CONFLICT(source_id) DO UPDATE SET revision=revision+1; END;
    CREATE TRIGGER backup_library_marks_update AFTER UPDATE ON library_marks BEGIN INSERT INTO backup_file_revisions SELECT new.asset_id,1
                        WHERE EXISTS (SELECT 1 FROM assets WHERE id=new.asset_id)
                        ON CONFLICT(asset_id) DO UPDATE SET revision=revision+1;INSERT INTO backup_root_revisions SELECT new.source_id,1
                        WHERE EXISTS (SELECT 1 FROM sources WHERE id=new.source_id)
                        ON CONFLICT(source_id) DO UPDATE SET revision=revision+1; END;
    CREATE TRIGGER backup_library_marks_delete AFTER DELETE ON library_marks BEGIN INSERT INTO backup_file_revisions SELECT old.asset_id,1
                        WHERE EXISTS (SELECT 1 FROM assets WHERE id=old.asset_id)
                        ON CONFLICT(asset_id) DO UPDATE SET revision=revision+1;INSERT INTO backup_root_revisions SELECT old.source_id,1
                        WHERE EXISTS (SELECT 1 FROM sources WHERE id=old.source_id)
                        ON CONFLICT(source_id) DO UPDATE SET revision=revision+1; END;
    CREATE TRIGGER backup_library_tags_insert AFTER INSERT ON library_tags BEGIN INSERT INTO backup_root_revisions SELECT new.source_id,1
                        WHERE EXISTS (SELECT 1 FROM sources WHERE id=new.source_id)
                        ON CONFLICT(source_id) DO UPDATE SET revision=revision+1; END;
    CREATE TRIGGER backup_library_tags_update AFTER UPDATE ON library_tags BEGIN INSERT INTO backup_root_revisions SELECT new.source_id,1
                        WHERE EXISTS (SELECT 1 FROM sources WHERE id=new.source_id)
                        ON CONFLICT(source_id) DO UPDATE SET revision=revision+1; END;
    CREATE TRIGGER backup_library_tags_delete AFTER DELETE ON library_tags BEGIN INSERT INTO backup_root_revisions SELECT old.source_id,1
                        WHERE EXISTS (SELECT 1 FROM sources WHERE id=old.source_id)
                        ON CONFLICT(source_id) DO UPDATE SET revision=revision+1; END;
    CREATE TRIGGER backup_library_renames_insert AFTER INSERT ON library_renames BEGIN INSERT INTO backup_root_revisions SELECT new.source_id,1
                        WHERE EXISTS (SELECT 1 FROM sources WHERE id=new.source_id)
                        ON CONFLICT(source_id) DO UPDATE SET revision=revision+1; END;
    CREATE TRIGGER backup_library_renames_update AFTER UPDATE ON library_renames BEGIN INSERT INTO backup_root_revisions SELECT new.source_id,1
                        WHERE EXISTS (SELECT 1 FROM sources WHERE id=new.source_id)
                        ON CONFLICT(source_id) DO UPDATE SET revision=revision+1; END;
    CREATE TRIGGER backup_library_renames_delete AFTER DELETE ON library_renames BEGIN INSERT INTO backup_root_revisions SELECT old.source_id,1
                        WHERE EXISTS (SELECT 1 FROM sources WHERE id=old.source_id)
                        ON CONFLICT(source_id) DO UPDATE SET revision=revision+1; END;
    CREATE TRIGGER backup_visual_assets_insert AFTER INSERT ON visual_assets BEGIN INSERT INTO backup_file_revisions SELECT new.asset_id,1
                        WHERE EXISTS (SELECT 1 FROM assets WHERE id=new.asset_id)
                        ON CONFLICT(asset_id) DO UPDATE SET revision=revision+1; END;
    CREATE TRIGGER backup_visual_assets_update AFTER UPDATE ON visual_assets BEGIN INSERT INTO backup_file_revisions SELECT new.asset_id,1
                        WHERE EXISTS (SELECT 1 FROM assets WHERE id=new.asset_id)
                        ON CONFLICT(asset_id) DO UPDATE SET revision=revision+1; END;
    CREATE TRIGGER backup_visual_assets_delete AFTER DELETE ON visual_assets BEGIN INSERT INTO backup_file_revisions SELECT old.asset_id,1
                        WHERE EXISTS (SELECT 1 FROM assets WHERE id=old.asset_id)
                        ON CONFLICT(asset_id) DO UPDATE SET revision=revision+1; END;
    CREATE TRIGGER backup_embedding_assets_insert AFTER INSERT ON embedding_assets BEGIN INSERT INTO backup_file_revisions SELECT new.asset_id,1
                        WHERE EXISTS (SELECT 1 FROM assets WHERE id=new.asset_id)
                        ON CONFLICT(asset_id) DO UPDATE SET revision=revision+1; END;
    CREATE TRIGGER backup_embedding_assets_update AFTER UPDATE ON embedding_assets BEGIN INSERT INTO backup_file_revisions SELECT new.asset_id,1
                        WHERE EXISTS (SELECT 1 FROM assets WHERE id=new.asset_id)
                        ON CONFLICT(asset_id) DO UPDATE SET revision=revision+1; END;
    CREATE TRIGGER backup_embedding_assets_delete AFTER DELETE ON embedding_assets BEGIN INSERT INTO backup_file_revisions SELECT old.asset_id,1
                        WHERE EXISTS (SELECT 1 FROM assets WHERE id=old.asset_id)
                        ON CONFLICT(asset_id) DO UPDATE SET revision=revision+1; END;
    CREATE TRIGGER backup_action_assets_insert AFTER INSERT ON action_assets BEGIN INSERT INTO backup_file_revisions SELECT new.asset_id,1
                        WHERE EXISTS (SELECT 1 FROM assets WHERE id=new.asset_id)
                        ON CONFLICT(asset_id) DO UPDATE SET revision=revision+1; END;
    CREATE TRIGGER backup_action_assets_update AFTER UPDATE ON action_assets BEGIN INSERT INTO backup_file_revisions SELECT new.asset_id,1
                        WHERE EXISTS (SELECT 1 FROM assets WHERE id=new.asset_id)
                        ON CONFLICT(asset_id) DO UPDATE SET revision=revision+1; END;
    CREATE TRIGGER backup_action_assets_delete AFTER DELETE ON action_assets BEGIN INSERT INTO backup_file_revisions SELECT old.asset_id,1
                        WHERE EXISTS (SELECT 1 FROM assets WHERE id=old.asset_id)
                        ON CONFLICT(asset_id) DO UPDATE SET revision=revision+1; END;
    PRAGMA user_version=1;
    """

    static let portable = """
    PRAGMA application_id=1447841603;
    PRAGMA user_version=1;

    CREATE TABLE IF NOT EXISTS images (sha256 TEXT PRIMARY KEY, size INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS scene_assets (sha256 TEXT PRIMARY KEY, engine TEXT NOT NULL, duration REAL NOT NULL);
    CREATE TABLE IF NOT EXISTS scene_frames (sha256 TEXT NOT NULL, time REAL NOT NULL, label TEXT NOT NULL, score REAL NOT NULL, PRIMARY KEY (sha256,time,label));
    CREATE TABLE IF NOT EXISTS vectors (sha256 TEXT NOT NULL, engine TEXT NOT NULL, time REAL NOT NULL, duration REAL NOT NULL, embedding BLOB NOT NULL, PRIMARY KEY (sha256,engine,time));
    CREATE TABLE IF NOT EXISTS action_assets (sha256 TEXT NOT NULL, engine TEXT NOT NULL, action_key TEXT NOT NULL, duration REAL NOT NULL, PRIMARY KEY (sha256,engine,action_key));
    CREATE TABLE IF NOT EXISTS action_windows (sha256 TEXT NOT NULL, engine TEXT NOT NULL, action_key TEXT NOT NULL, time REAL NOT NULL, status TEXT NOT NULL, PRIMARY KEY (sha256,engine,action_key,time));
    CREATE TABLE IF NOT EXISTS manual_marks (id TEXT PRIMARY KEY, sha256 TEXT NOT NULL, time REAL NOT NULL, label TEXT NOT NULL, updated_ns INTEGER NOT NULL, deleted INTEGER NOT NULL);
    CREATE INDEX IF NOT EXISTS portable_manual_marks_by_hash ON manual_marks(sha256);
    CREATE TABLE IF NOT EXISTS library_identity (library_id TEXT PRIMARY KEY);
    CREATE TABLE IF NOT EXISTS library_marks (library_id TEXT NOT NULL, id TEXT NOT NULL, sha256 TEXT NOT NULL, time REAL NOT NULL, label TEXT NOT NULL, updated_ns INTEGER NOT NULL, deleted INTEGER NOT NULL, PRIMARY KEY(library_id,id));
    CREATE INDEX IF NOT EXISTS portable_library_marks_by_hash ON library_marks(library_id,sha256);
    CREATE INDEX IF NOT EXISTS portable_library_marks_by_sha ON library_marks(sha256);
    CREATE TABLE IF NOT EXISTS library_tags (library_id TEXT NOT NULL, name TEXT NOT NULL, updated_ns INTEGER NOT NULL, deleted INTEGER NOT NULL, PRIMARY KEY(library_id,name));
    CREATE TABLE IF NOT EXISTS library_renames (library_id TEXT NOT NULL, old_name TEXT NOT NULL, new_name TEXT NOT NULL, updated_ns INTEGER NOT NULL, PRIMARY KEY(library_id,old_name));
    """
}
