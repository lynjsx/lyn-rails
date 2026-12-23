PRAGMA foreign_keys=OFF;
BEGIN TRANSACTION;
CREATE TABLE _lyn_migrations (name VARCHAR(255) PRIMARY KEY, applied_at TEXT NOT NULL, batch INTEGER NOT NULL DEFAULT 1);
INSERT INTO _lyn_migrations VALUES('20260101000000_create_users','2026-12-23T18:35:39Z',1);
CREATE TABLE IF NOT EXISTS "users" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "email" VARCHAR(255) NOT NULL UNIQUE,
  "password_hash" VARCHAR(255) NOT NULL,
  "role" VARCHAR(40) NOT NULL DEFAULT 'member',
  "created_at" DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  "updated_at" DATETIME NULL
);
INSERT INTO users VALUES(1,'ada@example.com','pbkdf2$600000$a1386e03672d70159586b62f2c7555a0$1f43944c8094f1127960fadde0f7e482c0da7689d63ac4b96e316a83c0afea77','member','2026-12-23 18:35:39',NULL);
INSERT INTO users VALUES(2,'bob@example.com','pbkdf2$600000$51bee88361e20d412d38059e8bae3175$9d30e479c1d5dbafc2769671c6e927b2b8db072d88bc591f683663f6916d6b4d','member','2026-12-23 18:35:39',NULL);
CREATE TABLE sent (order_id INTEGER);
INSERT INTO sent VALUES(1);
CREATE TABLE lyn_permission_objects (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  perm_key TEXT NOT NULL UNIQUE,
  label TEXT NOT NULL DEFAULT '',
  category TEXT NOT NULL DEFAULT 'General',
  description TEXT,
  is_custom INTEGER NOT NULL DEFAULT 1,
  created_at TEXT,
  updated_at TEXT
);
INSERT INTO lyn_permission_objects VALUES(1,'orders.refund','Refund orders','Orders','',1,'2026-12-23 18:35:39',NULL);
CREATE TABLE lyn_roles (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  slug TEXT NOT NULL UNIQUE,
  name TEXT NOT NULL,
  description TEXT,
  is_system INTEGER NOT NULL DEFAULT 0,
  created_at TEXT,
  updated_at TEXT
);
INSERT INTO lyn_roles VALUES(2,'editor','Editor','',0,'2026-12-23 18:35:39',NULL);
INSERT INTO lyn_roles VALUES(3,'viewer','Viewer','',0,'2026-12-23 18:35:39',NULL);
CREATE TABLE lyn_role_permissions (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  role_id INTEGER NOT NULL,
  permission_key TEXT NOT NULL,
  UNIQUE(role_id, permission_key)
);
INSERT INTO lyn_role_permissions VALUES(2,2,'orders.edit');
INSERT INTO lyn_role_permissions VALUES(3,3,'orders.view');
CREATE TABLE lyn_user_groups (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  slug TEXT NOT NULL UNIQUE,
  name TEXT NOT NULL,
  description TEXT,
  created_at TEXT,
  updated_at TEXT
);
INSERT INTO lyn_user_groups VALUES(1,'staff','Staff','','2026-12-23 18:35:39',NULL);
CREATE TABLE lyn_user_group_members (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  group_id INTEGER NOT NULL,
  user_id TEXT NOT NULL,
  UNIQUE(group_id, user_id)
);
INSERT INTO lyn_user_group_members VALUES(1,1,'2');
CREATE TABLE lyn_group_roles (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  group_id INTEGER NOT NULL,
  role_id INTEGER NOT NULL,
  UNIQUE(group_id, role_id)
);
INSERT INTO lyn_group_roles VALUES(1,1,2);
CREATE TABLE lyn_user_roles (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  user_id TEXT NOT NULL,
  role_id INTEGER NOT NULL,
  UNIQUE(user_id, role_id)
);
INSERT INTO lyn_user_roles VALUES(1,'1',3);
CREATE TABLE _lyn_jobs (
  id TEXT PRIMARY KEY, name TEXT NOT NULL, status TEXT NOT NULL, priority INTEGER NOT NULL DEFAULT 0,
  available_at REAL NOT NULL, lease_until REAL, unique_key TEXT, owner TEXT, created_at REAL NOT NULL,
  claim TEXT, record TEXT NOT NULL
);
INSERT INTO _lyn_jobs VALUES('job_59067e960c38','invoice','completed',0,1798050939.604795932,NULL,NULL,NULL,1798050939.604795932,'2617160aa478d0d7','{"id":"job_59067e960c38","name":"invoice","payload":{"order":1},"status":"completed","percent":100,"message":"Sent","attempts":1,"max_attempts":2,"priority":0,"unique_key":null,"owner":null,"available_at":1798050939.604796,"lease_until":null,"created_at":1798050939.604796,"error":null,"result":1}');
INSERT INTO _lyn_jobs VALUES('job_1933be4d2ee2','invoice','failed',0,1798050939.607584,NULL,NULL,NULL,1798050939.607584,'6dd69ad0cdfc3d39','{"id":"job_1933be4d2ee2","name":"invoice","payload":{"order":3},"status":"failed","percent":0,"message":"Failed: No paper for 3","attempts":1,"max_attempts":1,"priority":0,"unique_key":null,"owner":null,"available_at":1798050939.607584,"lease_until":null,"created_at":1798050939.607584,"error":"No paper for 3","result":null}');
INSERT INTO _lyn_jobs VALUES('job_cb58a296caad','invoice','queued',5,1798050939.608084918,NULL,'o4','1',1798050939.608084918,NULL,'{"id":"job_cb58a296caad","name":"invoice","payload":{"order":4},"status":"queued","percent":0,"message":"Queued","attempts":0,"max_attempts":2,"priority":5,"unique_key":"o4","owner":"1","available_at":1798050939.608085,"lease_until":null,"created_at":1798050939.608085,"error":null,"result":null}');
INSERT INTO _lyn_jobs VALUES('job_a0a8a74d4921','invoice','queued',0,1798050969.608316899,NULL,NULL,NULL,1798050939.608316899,NULL,'{"id":"job_a0a8a74d4921","name":"invoice","payload":{"order":5},"status":"queued","percent":0,"message":"Queued","attempts":0,"max_attempts":2,"priority":0,"unique_key":null,"owner":null,"available_at":1798050969.608317,"lease_until":null,"created_at":1798050939.608317,"error":null,"result":null}');
INSERT INTO _lyn_jobs VALUES('job_583b77cfa06e','invoice','running',0,1798050939.608442069,1798050999.608442069,NULL,NULL,1798050939.608442069,'dead','{"id":"job_583b77cfa06e","name":"invoice","payload":{"order":6},"status":"running","percent":0,"message":"Queued","attempts":1,"max_attempts":2,"priority":0,"unique_key":null,"owner":null,"available_at":1798050939.608442,"lease_until":1798050999.608442,"created_at":1798050939.608442,"error":null,"result":null}');
CREATE TABLE _lyn_live_events (id INTEGER PRIMARY KEY AUTOINCREMENT, channel TEXT NOT NULL, event TEXT NOT NULL DEFAULT 'change', payload TEXT, created_at INTEGER NOT NULL);
INSERT INTO _lyn_live_events VALUES(2,'jobs','change','{"id":"job_59067e960c38","name":"invoice","status":"queued","percent":0}',1798050939);
INSERT INTO _lyn_live_events VALUES(4,'jobs','change','{"id":"job_59067e960c38","name":"invoice","status":"running","percent":0}',1798050939);
INSERT INTO _lyn_live_events VALUES(6,'jobs','change','{"id":"job_59067e960c38","name":"invoice","status":"completed","percent":100}',1798050939);
INSERT INTO _lyn_live_events VALUES(8,'jobs','change','{"id":"job_59067e960c38","name":"invoice","status":"completed","percent":100}',1798050939);
INSERT INTO _lyn_live_events VALUES(10,'jobs','change','{"id":"job_1933be4d2ee2","name":"invoice","status":"queued","percent":0}',1798050939);
INSERT INTO _lyn_live_events VALUES(12,'jobs','change','{"id":"job_1933be4d2ee2","name":"invoice","status":"running","percent":0}',1798050939);
INSERT INTO _lyn_live_events VALUES(14,'jobs','change','{"id":"job_1933be4d2ee2","name":"invoice","status":"failed","percent":0}',1798050939);
INSERT INTO _lyn_live_events VALUES(16,'jobs','change','{"id":"job_cb58a296caad","name":"invoice","status":"queued","percent":0}',1798050939);
INSERT INTO _lyn_live_events VALUES(18,'jobs','change','{"id":"job_a0a8a74d4921","name":"invoice","status":"queued","percent":0}',1798050939);
INSERT INTO _lyn_live_events VALUES(20,'jobs','change','{"id":"job_583b77cfa06e","name":"invoice","status":"queued","percent":0}',1798050939);
INSERT INTO _lyn_live_events VALUES(21,'orders','change','{"n":0}',1798050939);
INSERT INTO _lyn_live_events VALUES(22,'orders','change','{"n":1}',1798050939);
INSERT INTO _lyn_live_events VALUES(23,'orders','change','{"n":2}',1798050939);
INSERT INTO sqlite_sequence VALUES('users',2);
INSERT INTO sqlite_sequence VALUES('lyn_roles',3);
INSERT INTO sqlite_sequence VALUES('lyn_role_permissions',3);
INSERT INTO sqlite_sequence VALUES('lyn_user_groups',1);
INSERT INTO sqlite_sequence VALUES('lyn_group_roles',1);
INSERT INTO sqlite_sequence VALUES('lyn_user_group_members',1);
INSERT INTO sqlite_sequence VALUES('lyn_user_roles',1);
INSERT INTO sqlite_sequence VALUES('lyn_permission_objects',1);
INSERT INTO sqlite_sequence VALUES('_lyn_live_events',23);
CREATE INDEX _lyn_jobs_due ON _lyn_jobs (status, priority, available_at);
CREATE INDEX _lyn_live_events_channel ON _lyn_live_events (channel, id);
COMMIT;
