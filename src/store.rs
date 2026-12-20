use crate::model::*;
use anyhow::{Context, Result, ensure};
use rusqlite::{Connection, OptionalExtension, Row, params, params_from_iter, types::Value};
use std::{
    fs,
    os::unix::fs::{DirBuilderExt, PermissionsExt},
    path::Path,
    time::Duration,
};

pub struct Store(Connection);

impl Store {
    pub fn open(root: &Path) -> Result<Self> {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(root)?;
        ensure!(root.symlink_metadata()?.is_dir(), "历史目录不可用");
        fs::set_permissions(root, fs::Permissions::from_mode(0o700))?;
        let path = root.join("history.sqlite3");
        let file = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .open(&path)?;
        file.set_permissions(fs::Permissions::from_mode(0o600))?;
        Self::initialize(Connection::open(path)?)
    }

    pub fn memory() -> Result<Self> {
        Self::initialize(Connection::open_in_memory()?)
    }

    fn initialize(mut db: Connection) -> Result<Self> {
        db.busy_timeout(Duration::from_secs(3))?;
        let version: i64 = db.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        ensure!(version <= 2, "历史库来自较新的 MyPaste，不能降级打开");
        db.execute_batch(
            "
            PRAGMA foreign_keys=ON;
            PRAGMA auto_vacuum=INCREMENTAL;
            PRAGMA journal_mode=WAL;
            PRAGMA secure_delete=ON;
            PRAGMA synchronous=NORMAL;
            PRAGMA temp_store=MEMORY;
            PRAGMA journal_size_limit=8388608;
            CREATE TABLE IF NOT EXISTS config(
                id INTEGER PRIMARY KEY CHECK(id=1), settings TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS boards(
                id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL COLLATE NOCASE UNIQUE,
                color INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS clips(
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                digest BLOB UNIQUE, kind INTEGER NOT NULL, title TEXT NOT NULL DEFAULT '',
                preview TEXT NOT NULL, detail TEXT NOT NULL, search TEXT NOT NULL,
                app TEXT NOT NULL, bundle TEXT NOT NULL,
                copied INTEGER NOT NULL, size INTEGER NOT NULL,
                visible INTEGER NOT NULL DEFAULT 1,
                board INTEGER REFERENCES boards(id) ON DELETE SET NULL, pinned INTEGER);
            CREATE TABLE IF NOT EXISTS formats(
                clip INTEGER NOT NULL REFERENCES clips(id) ON DELETE CASCADE,
                item INTEGER NOT NULL, uti TEXT NOT NULL, content BLOB NOT NULL,
                PRIMARY KEY(clip,item,uti)) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS pins ON clips(board, pinned DESC, id DESC);
            ",
        )?;
        if version < 2 {
            let tx = db.transaction()?;
            // A 0.1 build can rewrite user_version after upgrading an existing database.
            if !tx.column_exists(None, "boards", "position")? {
                tx.execute_batch("ALTER TABLE boards ADD COLUMN position INTEGER; UPDATE boards SET position=id;")?;
            }
            if !tx.column_exists(None, "clips", "used")? {
                tx.execute_batch("ALTER TABLE clips ADD COLUMN used INTEGER;")?;
            }
            tx.execute_batch(
                "DROP INDEX IF EXISTS recent;
             CREATE INDEX IF NOT EXISTS by_usage ON clips(visible,coalesce(used,copied) DESC,id DESC);
             PRAGMA user_version=2;",
            )?;
            tx.commit()?;
        }
        Ok(Self(db))
    }

    pub fn settings(&self) -> Result<Settings> {
        let raw: Option<String> = self
            .0
            .query_row("SELECT settings FROM config WHERE id=1", [], |r| r.get(0))
            .optional()?;
        Ok(match raw {
            Some(s) => serde_json::from_str(&s).context("无法读取设置")?,
            None => Settings::default(),
        })
    }

    pub fn save_settings(&self, config: &Settings) -> Result<()> {
        self.0.execute(
            "INSERT OR REPLACE INTO config VALUES(1,?1)",
            [serde_json::to_string(config)?],
        )?;
        Ok(())
    }

    pub fn boards(&self) -> Result<Vec<Board>> {
        let mut stmt = self
            .0
            .prepare("SELECT id, name, color FROM boards ORDER BY coalesce(position,id),id")?;
        Ok(stmt
            .query_map([], |row| {
                Ok(Board {
                    id: row.get(0)?,
                    name: row.get(1)?,
                    color: row.get(2)?,
                })
            })?
            .collect::<rusqlite::Result<_>>()?)
    }

    pub fn put_board(&self, id: Option<Id>, name: &str, color: u32) -> Result<Id> {
        let name = name.trim();
        ensure!(
            !name.is_empty() && name.chars().count() <= 32,
            "分类名称请填写 1 至 32 个字符"
        );
        ensure!(
            !self.0.query_row(
                "SELECT EXISTS(SELECT 1 FROM boards WHERE name=? AND id<>?)",
                params![name, id.unwrap_or(0)],
                |r| r.get::<_, bool>(0)
            )?,
            "已有同名分类"
        );
        if let Some(id) = id {
            self.0.execute(
                "UPDATE boards SET name=?,color=? WHERE id=?",
                params![name, color, id],
            )?;
            Ok(id)
        } else {
            self.0.execute(
                "INSERT INTO boards(name,color,position) VALUES(?,?,(SELECT coalesce(max(position),0)+1 FROM boards))",
                params![name, color],
            )?;
            Ok(self.0.last_insert_rowid())
        }
    }

    // Deleting a board should not lose any clips, even after a history clear.
    pub fn remove_board(&mut self, id: Id) -> Result<()> {
        let tx = self.0.transaction()?;
        tx.execute(
            "UPDATE clips SET board=NULL, pinned=NULL,visible=1 WHERE board=?",
            [id],
        )?;
        tx.execute("DELETE FROM boards WHERE id=?", [id])?;
        tx.commit()?;
        Ok(())
    }

    pub fn pin(&mut self, ids: &[Id], board: Option<Id>) -> Result<()> {
        let tx = self.0.transaction()?;
        let first: i64 =
            tx.query_row("SELECT COALESCE(MAX(pinned),0)+1 FROM clips", [], |row| {
                row.get(0)
            })?;
        for (index, &id) in ids.iter().rev().enumerate() {
            tx.execute("UPDATE clips SET board=?1, pinned=?2, visible=CASE WHEN ?1 IS NULL THEN 1 ELSE visible END WHERE id=?3",
                params![board,board.map(|_| first + index as i64),id])?;
        }
        tx.commit()?;
        Ok(())
    }

    // A nil board reorders tabs. Otherwise move records to that board before
    // the drop target, preserving the relative order of a multi-selection.
    pub fn reorder(&mut self, moving: &[Id], board: Option<Id>, before: Option<Id>) -> Result<()> {
        use std::collections::HashSet;
        let keys: HashSet<_> = moving.iter().copied().collect();
        ensure!(
            !moving.is_empty() && keys.len() == moving.len() && keys.len() <= MAX_ITEMS,
            "无效的拖动选择"
        );
        let mut order = if let Some(b) = board {
            self.find(&Query {
                board: Some(b),
                ..Default::default()
            })?
        } else {
            self.boards()?.into_iter().map(|b| b.id).collect()
        };
        if before.is_some_and(|id| keys.contains(&id)) {
            return Ok(());
        }
        order.retain(|id| !keys.contains(id));
        let index = match before {
            Some(id) => order.iter().position(|k| *k == id).context("目标已变化")?,
            None => order.len(),
        };
        order.splice(index..index, moving.iter().copied());
        let tx = self.0.transaction()?;
        for (i, id) in order.iter().enumerate() {
            let changed = if let Some(b) = board {
                tx.execute(
                    "UPDATE clips SET board=?, pinned=? WHERE id=?",
                    params![b, (order.len() - i) as i64, id],
                )?
            } else {
                tx.execute(
                    "UPDATE boards SET position=? WHERE id=?",
                    params![(i + 1) as i64, id],
                )?
            };
            ensure!(changed == 1, "项目已被移除");
        }
        tx.commit()?;
        Ok(())
    }

    pub fn capture(&mut self, payload: &Payload, source: &Source, time: i64) -> Result<Id> {
        payload.validate()?;
        let hash = payload.digest();
        let tx = self.0.transaction()?;
        let existing: Option<Id> = tx
            .query_row("SELECT id FROM clips WHERE digest=?", [&hash[..]], |r| {
                r.get(0)
            })
            .optional()?;
        let id = match existing {
            Some(id) => {
                tx.execute(
                    "UPDATE clips SET copied=?,used=NULL,visible=1,app=?,bundle=? WHERE id=?",
                    params![time, source.name, source.bundle, id],
                )?;
                id
            }
            None => {
                let (kind, text, detail) = payload.describe();
                let preview: String = text.chars().take(640).collect();
                tx.execute(
                    "INSERT INTO clips(digest,kind,preview,detail,search,app,bundle,copied,size)
                    VALUES(?,?,?,?,?,?,?,?,?)",
                    params![
                        &hash[..],
                        kind as i64,
                        preview,
                        detail,
                        search_value(kind, &text),
                        source.name,
                        source.bundle,
                        time,
                        payload.size() as i64
                    ],
                )?;
                let id = tx.last_insert_rowid();
                write_parts(&tx, id, payload)?;
                id
            }
        };
        tx.commit()?;
        Ok(id)
    }

    pub fn create(&mut self, payload: &Payload, board: Option<Id>, time: i64) -> Result<Id> {
        payload.validate()?;
        let (kind, text, detail) = payload.describe();
        let s = Source::local();
        let tx = self.0.transaction()?;
        tx.execute(
            "INSERT INTO clips(kind,preview,detail,search,app,bundle,copied,size,board,pinned)
             VALUES(?,?,?,?,?,?,?,?,?,(SELECT COALESCE(MAX(pinned),0)+1 FROM clips))",
            params![
                kind as i64,
                text.chars().take(640).collect::<String>(),
                detail,
                search_value(kind, &text),
                s.name,
                s.bundle,
                time,
                payload.size() as i64,
                board
            ],
        )?;
        let id = tx.last_insert_rowid();
        write_parts(&tx, id, payload)?;
        tx.commit()?;
        Ok(id)
    }

    pub fn rename(&self, id: Id, title: &str) -> Result<()> {
        ensure!(title.trim().chars().count() <= 120, "标题最多 120 个字符");
        self.0.execute(
            "UPDATE clips SET title=? WHERE id=?",
            params![title.trim(), id],
        )?;
        Ok(())
    }

    pub fn edit(&mut self, id: Id, payload: &Payload) -> Result<()> {
        payload.validate()?;
        let (kind, text, detail) = payload.describe();
        let hash = payload.digest();
        let tx = self.0.transaction()?;
        // Manual edits are independent when another record already has this payload.
        tx.execute("UPDATE clips SET digest=CASE WHEN EXISTS(SELECT 1 FROM clips WHERE digest=?1 AND id<>?2)
                    THEN NULL ELSE ?1 END, kind=?3,preview=?4,detail=?5,search=?6,size=?7 WHERE id=?2",
            params![&hash[..],id,kind as i64,text.chars().take(640).collect::<String>(),detail,search_value(kind,&text),payload.size() as i64])?;
        tx.execute("DELETE FROM formats WHERE clip=?", [id])?;
        write_parts(&tx, id, payload)?;
        tx.commit()?;
        Ok(())
    }

    pub fn promote(&mut self, ids: &[Id], time: i64) -> Result<()> {
        let tx = self.0.transaction()?;
        for (idx, &id) in ids.iter().enumerate() {
            tx.execute(
                "UPDATE clips SET used=?,visible=1 WHERE id=?",
                params![time - (idx as i64), id],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn payload(&self, id: Id) -> Result<Payload> {
        let mut stmt = self.0.prepare_cached(
            "SELECT item,uti,content FROM formats WHERE clip=? ORDER BY item,uti",
        )?;
        let mut rows = stmt.query([id])?;
        let mut parts: Vec<Part> = vec![];
        while let Some(row) = rows.next()? {
            let index = row.get::<_, i64>(0)? as usize;
            ensure!(index <= parts.len() && index < MAX_ITEMS, "剪贴板记录损坏");
            if index == parts.len() {
                parts.push(Part::new());
            }
            parts[index].insert(row.get(1)?, row.get(2)?);
        }
        let result = Payload(parts);
        result.validate()?;
        Ok(result)
    }

    pub fn compose(&self, ids: &[Id], plain: bool) -> Result<Payload> {
        ensure!(ids.len() <= MAX_ITEMS, "一次最多选取 {MAX_ITEMS} 项");
        let mut data = vec![];
        let mut bytes = 0;
        for id in ids {
            let item = self.payload(*id)?;
            bytes += item.size();
            ensure!(bytes <= MAX_BYTES, "选中的内容总计超过 64 MB");
            data.push(item);
        }
        Payload::combine(data, plain)
    }

    pub fn card(&self, id: Id) -> Result<Card> {
        let mut stmt = self.0.prepare_cached(
            "SELECT id,kind,title,preview,detail,app,bundle,copied,board FROM clips WHERE id=?",
        )?;
        Ok(stmt.query_row([id], card_from_row)?)
    }

    pub fn sources(&self) -> Result<Vec<(String, String)>> {
        let mut stmt=self.0.prepare("SELECT bundle,MAX(app) FROM clips WHERE bundle <> '' GROUP BY bundle ORDER BY MAX(app) COLLATE NOCASE")?;
        Ok(stmt
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<rusqlite::Result<_>>()?)
    }

    // Only ids are loaded for navigation. Binary formats and previews are fetched
    // for the visible page, so hundreds of screenshots don't enlarge the panel.
    pub fn find(&self, query: &Query) -> Result<Vec<Id>> {
        let mut sql =
            String::from("SELECT c.id FROM clips c LEFT JOIN boards b ON b.id=c.board WHERE ");
        let mut args = Vec::<Value>::new();
        if let Some(b) = query.board {
            sql.push_str("c.board=?");
            args.push(b.into());
        } else if query.searching() {
            sql.push('1');
        } else {
            sql.push_str("c.visible=1");
        }
        if let Some(k) = query.kind {
            sql.push_str(" AND c.kind=?");
            args.push((k as i64).into());
        }
        if let Some(src) = &query.source {
            sql.push_str(" AND c.bundle=?");
            args.push(src.clone().into());
        }
        if let Some(since) = query.since {
            sql.push_str(" AND c.copied>=?");
            args.push(since.into());
        }
        for term in query.text.split_whitespace().take(32) {
            let term = term.to_lowercase();
            if let Some(app) = term.strip_prefix("app:") {
                sql.push_str(" AND instr(lower(c.app||' '||c.bundle),?)>0");
                args.push(app.to_string().into());
            } else if let Some(kind) = term.strip_prefix("type:") {
                sql.push_str(" AND instr(substr(c.search,1,instr(c.search,char(10))-1),?)>0");
                args.push(kind.to_string().into());
            } else {
                sql.push_str(" AND (instr(c.search,?)>0 OR instr(lower(c.title||' '||c.app||' '||c.bundle||' '||coalesce(b.name,'')),?)>0)");
                args.push(term.clone().into());
                args.push(term.into());
            }
        }
        sql.push_str(if query.board.is_some() && !query.searching() {
            " ORDER BY c.pinned DESC,c.id DESC"
        } else {
            " ORDER BY coalesce(c.used,c.copied) DESC,c.id DESC"
        });
        let mut stmt = self.0.prepare_cached(&sql)?;
        Ok(stmt
            .query_map(params_from_iter(args), |r| r.get(0))?
            .collect::<rusqlite::Result<_>>()?)
    }

    // One bounded, connection-private undo step. No trash is written to disk.
    pub fn delete(&mut self, ids: &[Id]) -> Result<bool> {
        let tx = self.0.transaction()?;
        tx.execute_batch(
            "DROP TABLE IF EXISTS temp.trash;
            DROP TABLE IF EXISTS temp.trash_data;
            CREATE TEMP TABLE trash AS SELECT * FROM clips WHERE 0;
            CREATE TEMP TABLE trash_data AS SELECT * FROM formats WHERE 0;",
        )?;
        for id in ids {
            tx.execute("INSERT INTO trash SELECT * FROM clips WHERE id=?", [id])?;
        }
        let size: i64 =
            tx.query_row("SELECT coalesce(sum(size),0) FROM trash", [], |r| r.get(0))?;
        let undo = size > 0 && size <= MAX_BYTES as i64;
        if undo {
            tx.execute_batch("INSERT INTO trash_data SELECT * FROM formats WHERE clip IN (SELECT id FROM trash);")?;
        }
        tx.execute_batch("DELETE FROM clips WHERE id IN (SELECT id FROM trash)")?;
        if !undo {
            tx.execute_batch("DROP TABLE trash; DROP TABLE trash_data;")?
        }
        tx.commit()?;
        Ok(undo)
    }

    pub fn restore(&mut self) -> Result<()> {
        let tx = self.0.transaction()?;
        tx.execute_batch(
            "UPDATE trash SET board=NULL,visible=1 WHERE board NOT IN (SELECT id FROM boards);
            UPDATE trash SET digest=NULL WHERE digest IN (SELECT digest FROM clips);
            INSERT INTO clips SELECT * FROM trash;
            INSERT INTO formats SELECT * FROM trash_data;
            DROP TABLE temp.trash; DROP TABLE temp.trash_data;",
        )
        .context("撤销已过期")?;
        tx.commit()?;
        Ok(())
    }

    pub fn expire(&mut self, cutoff: i64) -> Result<usize> {
        let tx = self.0.transaction()?;
        tx.execute_batch("DROP TABLE IF EXISTS temp.trash; DROP TABLE IF EXISTS temp.trash_data;")?;
        let removed = tx.execute(
            "DELETE FROM clips WHERE board IS NULL AND copied < ?",
            [cutoff],
        )?;
        let hidden = tx.execute(
            "UPDATE clips SET visible=0 WHERE visible=1 AND board IS NOT NULL AND copied < ?",
            [cutoff],
        )?;
        tx.commit()?;
        if removed > 0 || cutoff == i64::MAX {
            // SQLite emits one row per reclaimed page. execute_batch steps
            // only once, so drain all rows before checkpointing the WAL.
            let vacuum = if cutoff == i64::MAX {
                "PRAGMA incremental_vacuum"
            } else {
                "PRAGMA incremental_vacuum(2048)"
            };
            let mut statement = self.0.prepare(vacuum)?;
            let mut pages = statement.query([])?;
            while pages.next()?.is_some() {}
            self.0.execute_batch("PRAGMA wal_checkpoint(TRUNCATE)")?;
        }
        Ok(removed + hidden)
    }

    pub fn clean(&mut self, days: i64, time: i64) -> Result<usize> {
        if days <= 0 {
            return Ok(0);
        }
        self.expire(time.saturating_sub(days.saturating_mul(86_400_000)))
    }
}

fn write_parts(tx: &Connection, id: Id, data: &Payload) -> Result<()> {
    let mut insert =
        tx.prepare_cached("INSERT INTO formats(clip,item,uti,content) VALUES(?,?,?,?)")?;
    for (idx, part) in data.0.iter().enumerate() {
        for (format, blob) in part {
            insert.execute(params![id, idx as i64, format, blob])?;
        }
    }
    Ok(())
}

fn search_value(kind: Kind, text: &str) -> String {
    format!("{}\n{}", kind.aliases(), text.to_lowercase())
}

fn card_from_row(r: &Row<'_>) -> rusqlite::Result<Card> {
    Ok(Card {
        id: r.get(0)?,
        kind: Kind::from_i64(r.get(1)?),
        title: r.get(2)?,
        snippet: r.get(3)?,
        detail: r.get(4)?,
        source: Source {
            name: r.get(5)?,
            bundle: r.get(6)?,
        },
        copied: r.get(7)?,
        board: r.get(8)?,
    })
}
#[cfg(test)]
mod tests {
    use super::*;
    fn save(db: &mut Store, body: &str, t: i64) -> Id {
        db.capture(
            &Payload::text(body),
            &Source {
                name: "Safari".into(),
                bundle: "com.apple.Safari".into(),
            },
            t,
        )
        .unwrap()
    }
    #[test]
    fn undo_and_clear() -> Result<()> {
        let mut db = Store::memory()?;
        let a = save(&mut db, "old", 1);
        assert!(db.delete(&[a])?);
        db.restore()?;
        assert_eq!(db.payload(a)?.plain().unwrap(), "old");
        assert!(db.restore().is_err());
        db.delete(&[a])?;
        db.expire(i64::MAX)?;
        assert!(db.restore().is_err());
        Ok(())
    }

    #[test]
    fn local_workflows() -> Result<()> {
        let mut db = Store::memory()?;
        let a = save(&mut db, "alpha", 1);
        let b = save(&mut db, "beta", 2);
        let c = save(&mut db, "gamma", 3);
        let x = db.put_board(None, "x", 1)?;
        let y = db.put_board(None, "y", 2)?;
        db.pin(&[a, b], Some(x))?;
        db.reorder(&[y], None, Some(x))?;
        assert_eq!(db.boards()?[0].id, y);
        db.reorder(&[c], Some(x), Some(b))?;
        let mut query = Query {
            board: Some(x),
            ..Default::default()
        };
        assert_eq!(db.find(&query)?, [a, c, b]);
        assert!(db.reorder(&[c], Some(x), Some(999)).is_err());
        assert_eq!(db.find(&query)?, [a, c, b]);
        db.pin(&[b], Some(y))?;
        query.text = "beta".into();
        assert!(db.find(&query)?.is_empty());
        db.promote(&[a], 1000)?;
        assert_eq!(db.card(a)?.copied, 1);
        assert_eq!(db.find(&Query::default())?[0], a);
        assert!(
            db.find(&Query {
                since: Some(20),
                ..Default::default()
            })?
            .is_empty()
        );
        Ok(())
    }

    #[test]
    fn migrate_v1_preserves_history_and_preferences() -> Result<()> {
        let db = Connection::open_in_memory()?;
        db.execute_batch("CREATE TABLE boards(id INTEGER PRIMARY KEY,name TEXT,color INTEGER);
         INSERT INTO boards VALUES(5,'work',1);
         CREATE TABLE clips(id INTEGER PRIMARY KEY,digest BLOB UNIQUE,kind INTEGER,title TEXT,preview TEXT,detail TEXT,search TEXT,app TEXT,bundle TEXT,copied INTEGER,size INTEGER,visible INTEGER,board INTEGER,pinned INTEGER);
         INSERT INTO clips VALUES(42,NULL,1,'','hello','','hello','x','x',30,5,1,5,1);
         CREATE TABLE config(id INTEGER PRIMARY KEY,settings TEXT);
         INSERT INTO config VALUES(1,'{\"days\":7,\"direct\":false}'); PRAGMA user_version=1;")?;
        let db = Store::initialize(db)?;
        assert_eq!(db.find(&Query::default())?, [42]);
        assert_eq!(db.card(42)?.board, Some(5));
        assert_eq!(db.settings()?.days, 7);
        assert!(!db.settings()?.direct);
        assert_eq!(
            db.0.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))?,
            2
        );
        let db = Store::initialize(db.0)?;
        db.0.execute_batch("PRAGMA user_version=1; UPDATE boards SET position=123;")?;
        let db = Store::initialize(db.0)?;
        assert_eq!(
            db.0.query_row("SELECT position FROM boards WHERE id=5", [], |r| r
                .get::<_, i64>(0))?,
            123
        );
        assert_eq!(db.card(42)?.board, Some(5));
        Ok(())
    }

    #[test]
    fn recopy_preserves_identity_and_pin() -> Result<()> {
        let mut db = Store::memory()?;
        let a = save(&mut db, "A", 1);
        let board = db.put_board(None, "资料", 0x223344)?;
        db.pin(&[a], Some(board))?;
        db.rename(a, "名称")?;
        let b = save(&mut db, "B", 2);
        assert_eq!(save(&mut db, "A", 3), a);
        assert_eq!(db.find(&Query::default())?, [a, b]);
        assert_eq!(db.card(a)?.board, Some(board));
        assert_eq!(db.card(a)?.title, "名称");
        db.delete(&[a])?;
        assert!(db.payload(a).is_err());
        assert_ne!(save(&mut db, "A", 4), a);
        Ok(())
    }

    #[test]
    fn clear_history_and_age_limit_leave_pins_searchable() -> Result<()> {
        let mut db = Store::memory()?;
        let board = db.put_board(None, "设计", 0xff00aa)?;
        let a = save(&mut db, "保留", 10);
        let b = save(&mut db, "过期", 11);
        let c = save(&mut db, "新", 12);
        db.pin(&[a], Some(board))?;
        db.expire(12)?;
        assert_eq!(db.find(&Query::default())?, [c]);
        assert!(db.payload(b).is_err());
        db.expire(i64::MAX)?;
        assert_eq!(
            db.find(&Query {
                board: Some(board),
                ..Default::default()
            })?,
            [a]
        );
        assert_eq!(
            db.find(&Query {
                text: "设计 保留".into(),
                ..Default::default()
            })?,
            [a]
        );
        db.remove_board(board)?;
        assert_eq!(db.find(&Query::default())?, [a]);
        Ok(())
    }

    #[test]
    fn search_tokens_sources_dates_and_literal_sql_metacharacters() -> Result<()> {
        let mut db = Store::memory()?;
        let a = save(&mut db, "https://example.org/测试?x=%25", 1);
        let b = save(&mut db, "今天…100%_ 正常", 2);
        let search = |q: &str| {
            db.find(&Query {
                text: q.into(),
                ..Default::default()
            })
        };
        assert_eq!(search("app:SAFari type:link 测试")?, [a]);
        assert_eq!(search("文本 今天 %_")?, [b]);
        assert_eq!(
            db.find(&Query {
                since: Some(2),
                ..Default::default()
            })?,
            [b]
        );
        assert!(search("xyz' OR 1=1")?.is_empty());
        assert_eq!(
            db.sources()?,
            [("com.apple.Safari".into(), "Safari".into())]
        );
        Ok(())
    }

    #[test]
    fn transaction_rolls_back_invalid_pin_edit_and_reorder_work() -> Result<()> {
        let mut db = Store::memory()?;
        let a = save(&mut db, "a", 1);
        let b = save(&mut db, "b", 2);
        assert!(db.pin(&[a, b], Some(324)).is_err());
        assert_eq!(db.card(b)?.board, None);
        db.edit(a, &Payload::text("b"))?;
        assert_eq!(db.payload(a)?, Payload::text("b"));
        db.promote(&[a, b], 30)?;
        assert_eq!(db.find(&Query::default())?, [a, b]);
        assert_eq!(db.compose(&[a, b], true)?.plain().unwrap(), "b\nb");
        Ok(())
    }

    #[test]
    fn full_clear_reclaims_large_image_pages() -> Result<()> {
        let mut db = Store::memory()?;
        let image = Payload(vec![Part::from([(
            "public.tiff".into(),
            vec![42; 9 * 1024 * 1024],
        )])]);
        db.create(&image, None, 1)?;
        assert_eq!(db.expire(i64::MAX)?, 1);
        let free: i64 =
            db.0.query_row("PRAGMA freelist_count", [], |row| row.get(0))?;
        assert_eq!(free, 0);
        Ok(())
    }

    #[test]
    fn reopen_database_restores_binary_parts_and_settings() -> Result<()> {
        let root =
            std::env::temp_dir().join(format!("mypaste-test-{}-{}", std::process::id(), now()));
        let payload = Payload(vec![
            Part::from([("public.png".into(), vec![1, 0, 2, 0, 3])]),
            Part::from([(TEXT.into(), "中文".as_bytes().to_vec())]),
        ]);
        let cfg = Settings {
            days: 7,
            plain: true,
            ..Default::default()
        };
        let id = {
            let mut db = Store::open(&root)?;
            db.save_settings(&cfg)?;
            db.create(&payload, None, 1)?
        };
        let db = Store::open(&root)?;
        assert_eq!(db.settings()?, cfg);
        assert_eq!(db.payload(id)?, payload);
        assert_eq!(root.metadata()?.permissions().mode() & 0o777, 0o700);
        assert_eq!(
            root.join("history.sqlite3")
                .metadata()?
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
        drop(db);
        fs::remove_dir_all(root)?;
        Ok(())
    }
}
