-- Dia TabStore schema as recovered from a first-run tabs.db (Dia 1.58.2), tables and indexes only.

CREATE TABLE "spaces" ("id" TEXT PRIMARY KEY NOT NULL, "title" TEXT NOT NULL, "creation_date" DATE NOT NULL, "last_updated_at" DATE NOT NULL, "theme" TEXT NOT NULL DEFAULT 'neutral', "theme_intensity" DOUBLE);
CREATE TABLE "nodes" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "kind" TEXT NOT NULL CHECK ("kind" IN ('tab', 'group', 'favorites', 'window', 'content_pane', 'pinned_container')), "entity_id" TEXT NOT NULL, "parent_id" INTEGER REFERENCES "nodes"("id") ON DELETE CASCADE, "order" INTEGER NOT NULL, "deleted_at" DATETIME, "space_id" TEXT NOT NULL DEFAULT '', UNIQUE ("parent_id", "order"));
CREATE TABLE "windows" ("id" TEXT PRIMARY KEY NOT NULL, "node_id" INTEGER NOT NULL UNIQUE REFERENCES "nodes"("id") ON DELETE CASCADE, "selected_tab_id" TEXT, "focused_space_id" TEXT);
CREATE TABLE "tabs" ("id" TEXT PRIMARY KEY NOT NULL, "node_id" INTEGER NOT NULL UNIQUE REFERENCES "nodes"("id") ON DELETE CASCADE, "creation_date" DATE NOT NULL, "last_active_date" DATE, "referrer_id" TEXT, "active_tab_id_before_creation" TEXT, "split_view_widths" TEXT, "pending_clean_date" DATETIME, "did_restore_from_clean_up" BOOLEAN DEFAULT 0, "content_presentation" TEXT, "task_id" TEXT);
CREATE TABLE "tab_groups" ("id" TEXT PRIMARY KEY NOT NULL, "node_id" INTEGER NOT NULL UNIQUE REFERENCES "nodes"("id") ON DELETE CASCADE, "creation_date" DATE NOT NULL, "title" TEXT, "theme" TEXT NOT NULL DEFAULT 'neutral', "icon" TEXT, "last_closed_at" DATETIME, "title_source" TEXT, "icon_source" TEXT, "behavior" TEXT, "open_new_tabs_in_group" BOOLEAN);
CREATE TABLE "content_panes" ("id" TEXT PRIMARY KEY NOT NULL, "node_id" INTEGER NOT NULL UNIQUE REFERENCES "nodes"("id") ON DELETE CASCADE, "creation_date" DATE NOT NULL, "last_active_date" DATE, "tab_session_id" INTEGER, "custom_title" TEXT, "custom_icon" TEXT, "variant" TEXT);
CREATE TABLE "web_contents" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "content_pane_id" NOT NULL REFERENCES "content_panes"("id") ON DELETE CASCADE, "url" TEXT NOT NULL, "title" TEXT);
CREATE TABLE "live_folders" ("group_id" TEXT PRIMARY KEY NOT NULL REFERENCES "tab_groups"("id") ON DELETE CASCADE, "data_source_type" TEXT NOT NULL, "data_source_config" TEXT, "last_fetch" TEXT, "hidden_item_ids" TEXT NOT NULL DEFAULT '[]', "last_successful_fetch" TEXT, "creation_mechanism" TEXT, "sets_custom_tab_title" BOOLEAN, "reinserted_item_ids" TEXT DEFAULT '[]', "first_successful_fetch" TEXT);
CREATE TABLE "live_items" ("item_id" TEXT PRIMARY KEY NOT NULL, "item_data" TEXT NOT NULL, "last_fetch" DATETIME NOT NULL, "last_viewed" DATETIME, "last_modified" DATETIME);
CREATE TABLE "live_item_tabs" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "tab_id" TEXT NOT NULL UNIQUE REFERENCES "tabs"("id") ON DELETE CASCADE, "live_item_id" TEXT NOT NULL);
CREATE TABLE "supertabs" ("id" TEXT PRIMARY KEY NOT NULL, "content_pane_id" NOT NULL REFERENCES "content_panes"("id") ON DELETE CASCADE, "blind_id" TEXT NOT NULL, "title" TEXT, "session_id" TEXT NOT NULL DEFAULT '');
CREATE TABLE "assistant_sessions" ("id" TEXT PRIMARY KEY NOT NULL, "tab_id" TEXT NOT NULL REFERENCES "tabs"("id") ON DELETE CASCADE, "blind_id" TEXT NOT NULL, "last_active_date" DATE, "restorable_layout_mode" TEXT);
CREATE TABLE "tab_tasks" ("content_pane_id" TEXT PRIMARY KEY NOT NULL REFERENCES "content_panes"("id") ON DELETE CASCADE, "task_id" TEXT NOT NULL);
CREATE TABLE "meeting_tab_groups" ("group_id" TEXT PRIMARY KEY NOT NULL REFERENCES "tab_groups"("id") ON DELETE CASCADE, "event_id" TEXT NOT NULL, "source_account_id" TEXT, "start_date" DATETIME NOT NULL, "end_date" DATETIME NOT NULL, "join_link" TEXT, "title" TEXT);
CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
CREATE INDEX "idx_node_deleted_at" ON "nodes"("deleted_at");
CREATE UNIQUE INDEX "idx_node_kind_entity_space" ON "nodes"("kind", "entity_id", "space_id");
CREATE INDEX "idx_node_parent" ON "nodes"("parent_id");
