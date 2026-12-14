use crate::{
    countries, models::normalized, Channel, ChannelPage, ChannelQuery, ChannelView, Country, Error,
    Group, Programme, ProgrammeMatch, ProgrammePage, ProgrammeQuery, Result,
};
use rusqlite::{params, Connection, OptionalExtension};
use std::path::Path;

pub struct Store {
    connection: Connection,
}

const GUIDE_INDEX: &str = "CREATE VIRTUAL TABLE IF NOT EXISTS programme_search USING fts5(title,description,category,content='programmes',content_rowid='rowid',tokenize='unicode61 remove_diacritics 2');
            CREATE TRIGGER IF NOT EXISTS programme_search_insert AFTER INSERT ON programmes BEGIN
                INSERT INTO programme_search(rowid,title,description,category) VALUES(new.rowid,new.title,new.description,new.category);
            END;
            CREATE TRIGGER IF NOT EXISTS programme_search_delete AFTER DELETE ON programmes BEGIN
                INSERT INTO programme_search(programme_search,rowid,title,description,category) VALUES('delete',old.rowid,old.title,old.description,old.category);
            END;
            CREATE TRIGGER IF NOT EXISTS programme_search_update AFTER UPDATE ON programmes BEGIN
                INSERT INTO programme_search(programme_search,rowid,title,description,category) VALUES('delete',old.rowid,old.title,old.description,old.category);
                INSERT INTO programme_search(rowid,title,description,category) VALUES(new.rowid,new.title,new.description,new.category);
            END;";

/// Serialize guide writers, but release the library lock between batches so
/// channel reads and favorite writes can use the live guide during indexing.
pub struct GuideBatch<'a> {
    rows: &'a [Programme],
    first: bool,
    publish: Option<i64>,
}

pub fn guide_batches(
    rows: &[Programme],
    updated: i64,
) -> Result<impl Iterator<Item = GuideBatch<'_>>> {
    if rows.is_empty() {
        return Err(Error::Invalid("The guide contains no matching programmes for the current time window. The previous guide has been kept. Check the XMLTV source in Settings.".into()));
    }
    let chunks = rows.chunks(512);
    let count = chunks.len();
    Ok(chunks.enumerate().map(move |(i, rows)| GuideBatch {
        rows,
        first: i == 0,
        publish: (i + 1 == count).then_some(updated),
    }))
}

const CHANNEL_FILTER: &str = " FROM channels c LEFT JOIN favourites f ON f.channel_id=c.id LEFT JOIN history h ON h.channel_id=c.id JOIN country_groups g ON g.group_name=c.group_name JOIN channel_sort s ON s.channel_id=c.id
    WHERE (?1='' OR c.search_name LIKE '%'||?1||'%' ESCAPE '\\') AND (?2 IS NULL OR c.group_name=?2)
    AND (?3=0 OR f.channel_id IS NOT NULL) AND (?4=0 OR h.channel_id IS NOT NULL) AND (?5 IS NULL OR g.country_code=?5)";

fn channel_search(query: &ChannelQuery) -> String {
    normalized(&query.search)
        .replace('\\', "\\\\")
        .replace('%', "\\%")
        .replace('_', "\\_")
}
fn channel_order(query: &ChannelQuery) -> &'static str {
    if query.history_only {
        "h.watched_at DESC,c.position"
    } else if query.favorites_only {
        "f.position,c.position,c.id"
    } else if query.alphabetical {
        "s.sort_name,c.name,c.id"
    } else {
        "c.position"
    }
}

impl Store {
    pub fn open(path: impl AsRef<Path>) -> Result<Self> {
        let mut connection = Connection::open(path)?;
        connection.busy_timeout(std::time::Duration::from_secs(5))?;
        connection.execute_batch("PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;
            CREATE TABLE IF NOT EXISTS channels (id TEXT PRIMARY KEY,name TEXT NOT NULL,search_name TEXT NOT NULL,group_name TEXT NOT NULL,logo TEXT,epg_id TEXT NOT NULL,stream_id INTEGER,position INTEGER NOT NULL);
            CREATE INDEX IF NOT EXISTS channels_group ON channels(group_name,position);
            CREATE TABLE IF NOT EXISTS favourites (channel_id TEXT PRIMARY KEY);
            CREATE TABLE IF NOT EXISTS history (channel_id TEXT PRIMARY KEY,watched_at INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS programmes (channel_id TEXT NOT NULL,title TEXT NOT NULL,description TEXT NOT NULL,start INTEGER NOT NULL,end INTEGER NOT NULL,category TEXT NOT NULL,PRIMARY KEY(channel_id,start,end,title));

            CREATE TABLE IF NOT EXISTS metadata (key TEXT PRIMARY KEY,value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS country_groups (group_name TEXT PRIMARY KEY,country_code TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS country_group_code ON country_groups(country_code);
            CREATE TABLE IF NOT EXISTS country_favourites (country_code TEXT PRIMARY KEY);
            CREATE TABLE IF NOT EXISTS channel_sort (channel_id TEXT PRIMARY KEY,sort_name TEXT NOT NULL);
            PRAGMA user_version=2;")?;
        // Upgrade existing favorites in provider order once, then retain their
        // independent order through catalog refreshes and app restarts.
        let has_position = connection
            .prepare("PRAGMA table_info(favourites)")?
            .query_map([], |row| row.get::<_, String>(1))?
            .collect::<std::result::Result<Vec<_>, _>>()?
            .iter()
            .any(|name| name == "position");
        if !has_position {
            let tx = connection.transaction()?;
            tx.execute_batch("ALTER TABLE favourites ADD COLUMN position INTEGER NOT NULL DEFAULT 0;
                UPDATE favourites SET position=COALESCE((SELECT position FROM channels WHERE id=channel_id), (SELECT COUNT(*) FROM channels)+rowid);")?;
            tx.commit()?;
        }
        connection.execute_batch(GUIDE_INDEX)?;
        let indexed: bool = connection.query_row(
            "SELECT EXISTS(SELECT 1 FROM metadata WHERE key='programme_search' AND value='1')",
            [],
            |r| r.get(0),
        )?;
        if !indexed {
            let tx = connection.transaction()?;
            tx.execute(
                "INSERT INTO programme_search(programme_search) VALUES('rebuild')",
                [],
            )?;
            tx.execute(
                "INSERT OR REPLACE INTO metadata VALUES('programme_search','1')",
                [],
            )?;
            tx.commit()?;
        }
        // Backfill cached libraries once; no provider refresh is required.
        let mapped: bool = connection.query_row(
            "SELECT EXISTS(SELECT 1 FROM metadata WHERE key='country_mapping' AND value='1')",
            [],
            |r| r.get(0),
        )?;
        if !mapped {
            let tx = connection.transaction()?;
            rebuild_countries(&tx)?;
            tx.commit()?;
        }
        Ok(Self { connection })
    }
    pub fn metadata(&self, key: &str) -> Result<Option<String>> {
        Ok(self
            .connection
            .query_row("SELECT value FROM metadata WHERE key=?1", [key], |r| {
                r.get(0)
            })
            .optional()?)
    }
    pub fn set_metadata(&self, key: &str, value: &str) -> Result<()> {
        self.connection.execute("INSERT INTO metadata VALUES (?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [key, value])?;
        Ok(())
    }
    pub fn channel_count(&self) -> Result<usize> {
        Ok(self
            .connection
            .query_row("SELECT COUNT(*) FROM channels", [], |r| r.get(0))?)
    }
    pub fn programme_count(&self) -> Result<usize> {
        Ok(self
            .connection
            .query_row("SELECT COUNT(*) FROM programmes", [], |r| r.get(0))?)
    }
    /// Short EPG entries do not establish that the full searchable guide loaded.
    /// Refresh independently of the catalog, including after an interrupted import.
    pub fn guide_needs_refresh(&self, now: i64) -> Result<bool> {
        let updated = self
            .metadata("guide_updated")?
            .and_then(|value| value.parse::<i64>().ok());
        if updated.is_none_or(|updated| updated > now || now.saturating_sub(updated) >= 21600) {
            return Ok(true);
        }
        let available: bool = self.connection.query_row(
            "SELECT EXISTS(SELECT 1 FROM programmes p JOIN channels c ON c.id=p.channel_id WHERE p.end>?1 AND p.start<?2)",
            params![now, now.saturating_add(172800)],
            |row| row.get(0),
        )?;
        Ok(!available)
    }
    pub fn all_channels(&self) -> Result<Vec<Channel>> {
        let mut statement = self.connection.prepare(
            "SELECT id,name,group_name,logo,epg_id,stream_id FROM channels ORDER BY position",
        )?;
        let rows = statement
            .query_map([], read_channel)?
            .collect::<std::result::Result<_, _>>()?;
        Ok(rows)
    }
    pub fn channel(&self, id: &str) -> Result<Channel> {
        self.connection
            .query_row(
                "SELECT id,name,group_name,logo,epg_id,stream_id FROM channels WHERE id=?1",
                [id],
                read_channel,
            )
            .optional()?
            .ok_or_else(|| {
                Error::Invalid("This channel is no longer in the current library.".into())
            })
    }
    pub fn replace_channels(&mut self, channels: &[Channel], updated_at: i64) -> Result<()> {
        self.replace_channels_impl(channels, updated_at, None)
    }
    /// Commit the account namespace and its catalog together for native shells.
    pub fn replace_catalog(
        &mut self,
        channels: &[Channel],
        updated_at: i64,
        namespace: &str,
    ) -> Result<()> {
        self.replace_channels_impl(channels, updated_at, Some(namespace))
    }
    fn replace_channels_impl(
        &mut self,
        channels: &[Channel],
        updated_at: i64,
        namespace: Option<&str>,
    ) -> Result<()> {
        if channels.is_empty() {
            return Err(Error::Invalid(
                "An empty import cannot replace the channel library.".into(),
            ));
        }
        let tx = self.connection.transaction()?;
        if let Some(namespace) = namespace {
            let old: Option<String> = tx
                .query_row(
                    "SELECT value FROM metadata WHERE key='namespace'",
                    [],
                    |row| row.get(0),
                )
                .optional()?;
            if old.as_deref() != Some(namespace) {
                tx.execute("DELETE FROM programmes", [])?;
                tx.execute("DELETE FROM metadata WHERE key='guide_updated'", [])?;
            }
            tx.execute("INSERT INTO metadata VALUES ('namespace',?1) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [namespace])?;
        }
        tx.execute("DELETE FROM channels", [])?;
        {
            let mut insert = tx.prepare("INSERT INTO channels VALUES (?1,?2,?3,?4,?5,?6,?7,?8)")?;
            for (index, c) in channels.iter().enumerate() {
                insert.execute(params![
                    c.id,
                    c.name,
                    normalized(&c.name),
                    c.group,
                    c.logo,
                    c.epg_id,
                    c.stream_id,
                    index
                ])?;
            }
        }
        tx.execute("INSERT INTO metadata VALUES ('channels_updated',?1) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [updated_at.to_string()])?;
        rebuild_countries(&tx)?;
        tx.commit()?;
        Ok(())
    }
    pub fn replace_programmes(&mut self, programmes: &[Programme], updated_at: i64) -> Result<()> {
        for batch in guide_batches(programmes, updated_at)? {
            self.write_guide_batch(batch)?;
        }
        Ok(())
    }

    pub fn write_guide_batch(&mut self, batch: GuideBatch<'_>) -> Result<()> {
        let tx = self.connection.transaction()?;
        if batch.first {
            // Discard interrupted imports. The primary key also indexes now/next.
            tx.execute_batch("DROP TABLE IF EXISTS incoming_search;
                DROP TABLE IF EXISTS incoming_programmes;
                CREATE TABLE incoming_programmes (channel_id TEXT NOT NULL,title TEXT NOT NULL,description TEXT NOT NULL,start INTEGER NOT NULL,end INTEGER NOT NULL,category TEXT NOT NULL,PRIMARY KEY(channel_id,start,end,title));
                CREATE VIRTUAL TABLE incoming_search USING fts5(title,description,category,content='programmes',content_rowid='rowid',tokenize='unicode61 remove_diacritics 2');")?;
        }
        {
            let mut insert =
                tx.prepare("INSERT OR IGNORE INTO incoming_programmes VALUES (?1,?2,?3,?4,?5,?6)")?;
            let mut index = tx.prepare("INSERT INTO incoming_search(rowid,title,description,category) VALUES (?1,?2,?3,?4)")?;
            for p in batch.rows {
                if insert.execute(params![
                    p.channel_id,
                    p.title,
                    p.description,
                    p.start,
                    p.end,
                    p.category
                ])? == 1
                {
                    index.execute(params![
                        tx.last_insert_rowid(),
                        p.title,
                        p.description,
                        p.category
                    ])?;
                }
            }
        }
        if let Some(updated_at) = batch.publish {
            // DROP bypasses row-by-row FTS deletion. Publish data, search and
            // freshness together, restoring the triggers used by short guides.
            tx.execute_batch(
                "DROP TABLE programme_search;
                DROP TABLE programmes;
                ALTER TABLE incoming_programmes RENAME TO programmes;
                ALTER TABLE incoming_search RENAME TO programme_search;",
            )?;
            tx.execute_batch(GUIDE_INDEX)?;
            tx.execute("INSERT INTO metadata VALUES ('guide_updated',?1) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [updated_at.to_string()])?;
        }
        tx.commit()?;
        Ok(())
    }
    pub fn merge_programmes(&mut self, programmes: &[Programme]) -> Result<()> {
        let tx = self.connection.transaction()?;
        {
            let mut insert = tx.prepare("INSERT INTO programmes VALUES (?1,?2,?3,?4,?5,?6) ON CONFLICT(channel_id,start,end,title) DO UPDATE SET description=excluded.description,category=excluded.category")?;
            for p in programmes {
                insert.execute(params![
                    p.channel_id,
                    p.title,
                    p.description,
                    p.start,
                    p.end,
                    p.category
                ])?;
            }
        }
        tx.commit()?;
        Ok(())
    }
    pub fn groups(&self) -> Result<Vec<Group>> {
        let mut statement = self.connection.prepare("SELECT group_name,COUNT(*) FROM channels GROUP BY group_name ORDER BY group_name COLLATE NOCASE")?;
        let rows = statement
            .query_map([], |r| {
                Ok(Group {
                    name: r.get(0)?,
                    count: r.get(1)?,
                })
            })?
            .collect::<std::result::Result<_, _>>()?;
        Ok(rows)
    }
    pub fn countries(&self) -> Result<Vec<Country>> {
        let mut statement = self.connection.prepare("SELECT g.country_code,c.group_name,COUNT(*),f.country_code IS NOT NULL FROM channels c JOIN country_groups g ON g.group_name=c.group_name LEFT JOIN country_favourites f ON f.country_code=g.country_code GROUP BY g.country_code,c.group_name ORDER BY c.group_name COLLATE NOCASE")?;
        let mut countries = std::collections::BTreeMap::<String, Country>::new();
        for row in statement.query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, usize>(2)?,
                r.get::<_, bool>(3)?,
            ))
        })? {
            let (code, group, count, favorite) = row?;
            let country = countries.entry(code.clone()).or_insert_with(|| Country {
                name: countries::name(&code)
                    .unwrap_or("International & unassigned")
                    .into(),
                code,
                count: 0,
                groups: vec![],
                favorite,
            });
            country.count += count;
            country.groups.push(Group { name: group, count });
        }
        let mut countries: Vec<_> = countries.into_values().collect();
        countries.sort_by_key(|c| {
            (
                !c.favorite,
                c.code == countries::UNASSIGNED,
                countries::sort_key(&c.name),
            )
        });
        Ok(countries)
    }
    pub fn favorite_country(&self, code: &str, favorite: bool) -> Result<()> {
        if countries::name(code).is_none() {
            return Err(Error::Invalid("Unknown country.".into()));
        }
        if favorite {
            self.connection.execute(
                "INSERT OR IGNORE INTO country_favourites VALUES (?1)",
                [code],
            )?;
        } else {
            self.connection.execute(
                "DELETE FROM country_favourites WHERE country_code=?1",
                [code],
            )?;
        }
        Ok(())
    }
    pub fn list(&self, query: &ChannelQuery, now: i64) -> Result<ChannelPage> {
        let search = channel_search(query);
        let filter = CHANNEL_FILTER;
        let total: usize = self.connection.query_row(
            &format!("SELECT COUNT(*){filter}"),
            params![
                search,
                query.group,
                query.favorites_only,
                query.history_only,
                query.country
            ],
            |r| r.get(0),
        )?;
        let order = channel_order(query);
        let sql = format!("SELECT c.id,c.name,c.group_name,c.logo,c.epg_id,c.stream_id,f.channel_id IS NOT NULL,h.watched_at{filter} ORDER BY {order} LIMIT ?6 OFFSET ?7");
        let mut statement = self.connection.prepare(&sql)?;
        let mut channels = statement
            .query_map(
                params![
                    search,
                    query.group,
                    query.favorites_only,
                    query.history_only,
                    query.country,
                    query.limit.unwrap_or(100).clamp(1, 200),
                    query.offset
                ],
                |r| {
                    Ok(ChannelView {
                        channel: read_channel(r)?,
                        favorite: r.get(6)?,
                        last_watched: r.get(7)?,
                        now: None,
                        next: None,
                    })
                },
            )?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        for c in &mut channels {
            c.now = self.current_programme(&c.channel.id, now)?;
            c.next = self.next_programme(&c.channel.id, now)?;
        }
        Ok(ChannelPage {
            channels,
            total,
            offset: query.offset,
        })
    }
    /// Resolve against the entire browsing scope, independent of loaded pages.
    /// Missing/removed anchors and empty/single-channel scopes do not retune.
    pub fn adjacent_channel(
        &self,
        query: &ChannelQuery,
        id: &str,
        direction: i32,
        now: i64,
    ) -> Result<Option<ChannelView>> {
        if direction != -1 && direction != 1 {
            return Err(Error::Invalid(
                "Channel direction must be left or right.".into(),
            ));
        }
        let sql = format!("WITH scoped AS (SELECT c.id,ROW_NUMBER() OVER (ORDER BY {})-1 AS position,COUNT(*) OVER () AS total{})
            SELECT (position+total+?7)%total FROM scoped WHERE id=?6 AND total>1", channel_order(query), CHANNEL_FILTER);
        let offset: Option<usize> = self
            .connection
            .query_row(
                &sql,
                params![
                    channel_search(query),
                    query.group,
                    query.favorites_only,
                    query.history_only,
                    query.country,
                    id,
                    direction
                ],
                |row| row.get(0),
            )
            .optional()?;
        let Some(offset) = offset else {
            return Ok(None);
        };
        let next_query = ChannelQuery {
            offset,
            limit: Some(1),
            ..query.clone()
        };
        Ok(self.list(&next_query, now)?.channels.into_iter().next())
    }
    pub fn schedule(&self, id: &str, from: i64, until: i64) -> Result<Vec<Programme>> {
        let mut statement = self.connection.prepare("SELECT channel_id,title,description,start,end,category FROM programmes WHERE channel_id=?1 AND end>?2 AND start<?3 ORDER BY start LIMIT 200")?;
        let rows = statement
            .query_map(params![id, from, until], read_programme)?
            .collect::<std::result::Result<_, _>>()?;
        Ok(rows)
    }
    /// Search the entire imported guide, independently of channel-list pagination.
    pub fn search_programmes(&self, query: &ProgrammeQuery) -> Result<ProgrammePage> {
        // Quote user tokens so FTS operators and punctuation cannot become query syntax.
        let search = query
            .search
            .split_whitespace()
            .map(|word| format!("\"{}\"*", word.replace('"', "\"\"")))
            .collect::<Vec<_>>()
            .join(" AND ");
        let filter = " FROM programmes p JOIN channels c ON c.id=p.channel_id
            JOIN country_groups g ON g.group_name=c.group_name
            LEFT JOIN favourites f ON f.channel_id=c.id
            WHERE (?1='' OR p.rowid IN (SELECT rowid FROM programme_search WHERE programme_search MATCH ?1))
            AND (?2 IS NULL OR g.country_code=?2) AND (?3 IS NULL OR c.group_name=?3)
            AND (?4=0 OR f.channel_id IS NOT NULL)
            AND (?5 IS NULL OR p.end>?5) AND (?6 IS NULL OR p.start<?6)";
        let args = params![
            search,
            query.country,
            query.group,
            query.favorites_only,
            query.from,
            query.until
        ];
        let total = self
            .connection
            .query_row(&format!("SELECT COUNT(*){filter}"), args, |r| r.get(0))?;
        let mut statement = self.connection.prepare(&format!(
            "SELECT c.id,c.name,c.group_name,c.logo,c.epg_id,c.stream_id,f.channel_id IS NOT NULL,
             p.channel_id,p.title,p.description,p.start,p.end,p.category {filter}
             ORDER BY p.start,c.search_name,c.id,p.end,p.title LIMIT ?7 OFFSET ?8"
        ))?;
        let results = statement
            .query_map(
                params![
                    search,
                    query.country,
                    query.group,
                    query.favorites_only,
                    query.from,
                    query.until,
                    query.limit.unwrap_or(100).clamp(1, 200),
                    query.offset
                ],
                |r| {
                    Ok(ProgrammeMatch {
                        channel: ChannelView {
                            channel: read_channel(r)?,
                            favorite: r.get(6)?,
                            last_watched: None,
                            now: None,
                            next: None,
                        },
                        programme: Programme {
                            channel_id: r.get(7)?,
                            title: r.get(8)?,
                            description: r.get(9)?,
                            start: r.get(10)?,
                            end: r.get(11)?,
                            category: r.get(12)?,
                        },
                    })
                },
            )?
            .collect::<std::result::Result<_, _>>()?;
        Ok(ProgrammePage {
            results,
            total,
            offset: query.offset,
        })
    }
    fn current_programme(&self, id: &str, now: i64) -> Result<Option<Programme>> {
        Ok(self.connection.query_row("SELECT channel_id,title,description,start,end,category FROM programmes WHERE channel_id=?1 AND start<=?2 AND end>?2 ORDER BY start DESC LIMIT 1", params![id,now], read_programme).optional()?)
    }
    fn next_programme(&self, id: &str, now: i64) -> Result<Option<Programme>> {
        Ok(self.connection.query_row("SELECT channel_id,title,description,start,end,category FROM programmes WHERE channel_id=?1 AND start>?2 ORDER BY start LIMIT 1", params![id,now], read_programme).optional()?)
    }
    pub fn favorite(&self, id: &str, favorite: bool) -> Result<()> {
        self.channel(id)?;
        if favorite {
            self.connection
                .execute("INSERT OR IGNORE INTO favourites(channel_id,position) SELECT ?1,COALESCE(MAX(position),-1)+1 FROM favourites", [id])?;
        } else {
            self.connection
                .execute("DELETE FROM favourites WHERE channel_id=?1", [id])?;
        }
        Ok(())
    }
    /// Move relative to a saved favorite, so filtered/paginated clients never
    /// overwrite the order of favorites they have not loaded.
    pub fn move_favorite(&mut self, id: &str, target_id: &str, before: bool) -> Result<()> {
        self.channel(id)?;
        self.channel(target_id)?;
        let tx = self.connection.transaction()?;
        let mut ids = tx
            .prepare("SELECT channel_id FROM favourites ORDER BY position,channel_id")?
            .query_map([], |row| row.get::<_, String>(0))?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        let source = ids
            .iter()
            .position(|value| value == id)
            .ok_or_else(|| Error::Invalid("Only favorite channels can be arranged.".into()))?;
        if !ids.iter().any(|value| value == target_id) {
            return Err(Error::Invalid(
                "The destination is no longer a favorite.".into(),
            ));
        }
        if id != target_id {
            let moved = ids.remove(source);
            let target = ids.iter().position(|value| value == target_id).unwrap();
            ids.insert(target + usize::from(!before), moved);
            let mut update = tx.prepare("UPDATE favourites SET position=?1 WHERE channel_id=?2")?;
            for (position, channel_id) in ids.iter().enumerate() {
                update.execute(params![position, channel_id])?;
            }
        }
        tx.commit()?;
        Ok(())
    }
    pub fn watched(&self, id: &str, now: i64) -> Result<()> {
        self.channel(id)?;
        self.connection.execute("INSERT INTO history VALUES (?1,?2) ON CONFLICT(channel_id) DO UPDATE SET watched_at=excluded.watched_at", params![id,now])?;
        Ok(())
    }
}

fn rebuild_countries(tx: &rusqlite::Transaction<'_>) -> Result<()> {
    tx.execute("DELETE FROM country_groups", [])?;
    let mut groups = tx.prepare("SELECT DISTINCT group_name FROM channels")?;
    for group in groups.query_map([], |r| r.get::<_, String>(0))? {
        let group = group?;
        tx.execute(
            "INSERT INTO country_groups VALUES (?1,?2)",
            params![group, countries::detect(&group)],
        )?;
    }
    tx.execute("DELETE FROM channel_sort", [])?;
    let mut channels = tx.prepare("SELECT id,name FROM channels")?;
    let mut insert = tx.prepare("INSERT INTO channel_sort VALUES (?1,?2)")?;
    for row in channels.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))? {
        let (id, name) = row?;
        insert.execute(params![id, countries::sort_key(&name)])?;
    }
    tx.execute("INSERT INTO metadata VALUES ('country_mapping','1') ON CONFLICT(key) DO UPDATE SET value=excluded.value", [])?;
    Ok(())
}

fn read_channel(row: &rusqlite::Row<'_>) -> rusqlite::Result<Channel> {
    Ok(Channel {
        id: row.get(0)?,
        name: row.get(1)?,
        group: row.get(2)?,
        logo: row.get(3)?,
        epg_id: row.get(4)?,
        stream_id: row.get(5)?,
    })
}
fn read_programme(row: &rusqlite::Row<'_>) -> rusqlite::Result<Programme> {
    Ok(Programme {
        channel_id: row.get(0)?,
        title: row.get(1)?,
        description: row.get(2)?,
        start: row.get(3)?,
        end: row.get(4)?,
        category: row.get(5)?,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    fn channels() -> Vec<Channel> {
        vec![
            Channel {
                id: "a".into(),
                name: "Ålesund 100%_HD".into(),
                group: "Nordic".into(),
                logo: None,
                epg_id: "a".into(),
                stream_id: Some(7),
            },
            Channel {
                id: "b".into(),
                name: "Other".into(),
                group: "News".into(),
                logo: None,
                epg_id: "b".into(),
                stream_id: Some(8),
            },
        ]
    }
    #[test]
    fn zapping_stays_in_scope_across_pages_and_wraps_in_saved_order() {
        let mut store = Store::open(":memory:").unwrap();
        let mut catalog = Vec::new();
        for index in 0..205 {
            let mut channel = channels()[0].clone();
            channel.id = format!("zap-{index}");
            channel.name = format!("Zap {index:03}");
            channel.group = if index == 203 {
                "NO| Sports"
            } else if index == 204 {
                "UK| News"
            } else {
                "NO| Norway"
            }
            .into();
            catalog.push(channel);
        }
        store.replace_channels(&catalog, 0).unwrap();
        let adjacent = |store: &Store, query: &ChannelQuery, id: &str, direction| {
            store
                .adjacent_channel(query, id, direction, 0)
                .unwrap()
                .map(|channel| channel.channel.id)
        };
        let category = ChannelQuery {
            group: Some("NO| Norway".into()),
            limit: Some(1),
            offset: 100,
            ..Default::default()
        };
        assert_eq!(
            adjacent(&store, &category, "zap-79", 1).as_deref(),
            Some("zap-80")
        );
        assert_eq!(
            adjacent(&store, &category, "zap-199", 1).as_deref(),
            Some("zap-200")
        );
        assert_eq!(
            adjacent(&store, &category, "zap-202", 1).as_deref(),
            Some("zap-0")
        );
        assert_eq!(
            adjacent(&store, &category, "zap-0", -1).as_deref(),
            Some("zap-202")
        );
        assert_eq!(adjacent(&store, &category, "zap-204", 1), None);
        let country = ChannelQuery {
            country: Some("no".into()),
            alphabetical: true,
            ..Default::default()
        };
        assert_eq!(
            adjacent(&store, &country, "zap-203", 1).as_deref(),
            Some("zap-0")
        );
        let searched = ChannelQuery {
            search: "Zap 10".into(),
            ..country.clone()
        };
        assert_eq!(
            adjacent(&store, &searched, "zap-109", 1).as_deref(),
            Some("zap-100")
        );
        assert_eq!(
            adjacent(
                &store,
                &ChannelQuery {
                    search: "Zap 000".into(),
                    ..Default::default()
                },
                "zap-0",
                1
            ),
            None
        );
        assert_eq!(
            adjacent(
                &store,
                &ChannelQuery {
                    search: "absent".into(),
                    ..Default::default()
                },
                "zap-0",
                1
            ),
            None
        );
        for id in ["zap-0", "zap-80", "zap-204"] {
            store.favorite(id, true).unwrap();
        }
        store.move_favorite("zap-204", "zap-0", true).unwrap();
        let favorites = ChannelQuery {
            favorites_only: true,
            alphabetical: true,
            ..Default::default()
        };
        assert_eq!(
            adjacent(&store, &favorites, "zap-204", 1).as_deref(),
            Some("zap-0")
        );
        assert_eq!(
            adjacent(&store, &favorites, "zap-80", 1).as_deref(),
            Some("zap-204")
        );
        assert_eq!(
            adjacent(
                &store,
                &ChannelQuery {
                    group: category.group.clone(),
                    ..favorites.clone()
                },
                "zap-80",
                1
            )
            .as_deref(),
            Some("zap-0")
        );
        store.favorite("zap-80", false).unwrap();
        assert_eq!(adjacent(&store, &favorites, "zap-80", 1), None);
        store.watched("zap-0", 10).unwrap();
        store.watched("zap-80", 20).unwrap();
        assert_eq!(
            adjacent(
                &store,
                &ChannelQuery {
                    history_only: true,
                    ..Default::default()
                },
                "zap-80",
                1
            )
            .as_deref(),
            Some("zap-0")
        );
        assert!(store.adjacent_channel(&category, "zap-0", 0, 0).is_err());
    }
    #[test]
    fn favorite_order_migrates_and_survives_restart_refresh_and_filtered_moves() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("favorites.db");
        let mut catalog = channels();
        for (id, name) in [("c", "Third"), ("d", "Fourth")] {
            let mut channel = catalog[0].clone();
            channel.id = id.into();
            channel.name = name.into();
            catalog.push(channel);
        }
        {
            let mut store = Store::open(&path).unwrap();
            store.replace_channels(&catalog, 0).unwrap();
            // Simulate the previously shipped one-column favorites table.
            store
                .connection
                .execute_batch(
                    "DROP TABLE favourites; CREATE TABLE favourites(channel_id TEXT PRIMARY KEY);
                INSERT INTO favourites VALUES ('d'),('c'),('b'),('a');",
                )
                .unwrap();
        }
        let query = ChannelQuery {
            favorites_only: true,
            alphabetical: true,
            ..Default::default()
        };
        let ids = |store: &Store, query: &ChannelQuery| {
            store
                .list(query, 0)
                .unwrap()
                .channels
                .into_iter()
                .map(|c| c.channel.id)
                .collect::<Vec<_>>()
        };
        {
            let mut store = Store::open(&path).unwrap();
            assert_eq!(ids(&store, &query), ["a", "b", "c", "d"]);
            store.move_favorite("d", "a", true).unwrap();
            assert_eq!(ids(&store, &query), ["d", "a", "b", "c"]);
            assert_eq!(
                ids(
                    &store,
                    &ChannelQuery {
                        group: Some("Nordic".into()),
                        ..query.clone()
                    }
                ),
                ["d", "a", "c"]
            );
            store.move_favorite("c", "d", true).unwrap();
            assert_eq!(ids(&store, &query), ["c", "d", "a", "b"]);
            assert_eq!(
                ids(
                    &store,
                    &ChannelQuery {
                        offset: 1,
                        limit: Some(2),
                        ..query.clone()
                    }
                ),
                ["d", "a"]
            );
            assert!(store.move_favorite("missing", "a", true).is_err());
            store.favorite("d", false).unwrap();
            assert!(store.move_favorite("c", "d", false).is_err());
            assert_eq!(ids(&store, &query), ["c", "a", "b"]);
            store.favorite("d", true).unwrap();
            store.favorite("c", true).unwrap(); // Idempotent favoriting retains its position.
            store.move_favorite("c", "d", false).unwrap();
            assert_eq!(ids(&store, &query), ["a", "b", "d", "c"]);
            store.move_favorite("a", "a", true).unwrap();
            catalog.reverse();
            store.replace_channels(&catalog, 1).unwrap();
        }
        let store = Store::open(&path).unwrap();
        assert_eq!(ids(&store, &query), ["a", "b", "d", "c"]);
        assert_eq!(ids(&store, &ChannelQuery::default()), ["d", "c", "b", "a"]);
    }

    #[test]
    fn full_guide_freshness_is_independent_of_channels_and_short_epg() {
        let mut store = Store::open(":memory:").unwrap();
        let now = 100_000;
        store.replace_channels(&channels(), now).unwrap();
        let event = Programme {
            channel_id: "a".into(),
            title: "News".into(),
            description: String::new(),
            start: now - 100,
            end: now + 200_000,
            category: String::new(),
        };
        store
            .merge_programmes(std::slice::from_ref(&event))
            .unwrap();
        assert!(
            store.guide_needs_refresh(now).unwrap(),
            "Playing a channel cannot mark the full guide fresh"
        );
        store
            .replace_programmes(std::slice::from_ref(&event), now)
            .unwrap();
        assert!(!store.guide_needs_refresh(now).unwrap());
        assert!(!store.guide_needs_refresh(now + 21599).unwrap());
        assert!(store.guide_needs_refresh(now + 21600).unwrap());
        store.replace_channels(&channels(), now + 21600).unwrap();
        assert!(
            store.guide_needs_refresh(now + 21600).unwrap(),
            "Refreshing channels cannot hide a stale guide"
        );
        assert!(
            store.guide_needs_refresh(now - 1).unwrap(),
            "Recover after a clock correction"
        );
        let expired = Programme { end: now, ..event };
        store.replace_programmes(&[expired], now).unwrap();
        assert!(
            store.guide_needs_refresh(now).unwrap(),
            "A recent import with expired coverage still needs refreshing"
        );
    }
    #[test]
    fn norway_hd_and_country_favorites_remain_available_during_guide_import() {
        let mut store = Store::open(":memory:").unwrap();
        let mut catalog = channels();
        catalog[0].group = "NO| HD".into();
        store.replace_channels(&catalog, 0).unwrap();
        let event = Programme {
            channel_id: "a".into(),
            title: "Cached".into(),
            description: String::new(),
            start: 100,
            end: 200,
            category: String::new(),
        };
        store
            .replace_programmes(std::slice::from_ref(&event), 10)
            .unwrap();
        let rows: Vec<_> = (0..1100)
            .map(|i| Programme {
                title: format!("Replacement {i}"),
                start: 100 + i * 100,
                end: 200 + i * 100,
                ..event.clone()
            })
            .collect();
        let query = ChannelQuery {
            country: Some("no".into()),
            group: Some("NO| HD".into()),
            alphabetical: true,
            ..Default::default()
        };
        let mut batches = guide_batches(&rows, 20).unwrap();
        store.write_guide_batch(batches.next().unwrap()).unwrap();
        store.favorite_country("no", true).unwrap();
        assert!(store.countries().unwrap()[0].favorite);
        assert_eq!(
            store.list(&query, 150).unwrap().channels[0]
                .now
                .as_ref()
                .unwrap()
                .title,
            "Cached"
        );
        assert_eq!(
            store.metadata("guide_updated").unwrap().as_deref(),
            Some("10")
        );
        // A new import must also recover from a partially written staging table.
        store.replace_programmes(&rows, 30).unwrap();
        assert!(store.countries().unwrap()[0].favorite);
        assert_eq!(
            store.list(&query, 150).unwrap().channels[0]
                .now
                .as_ref()
                .unwrap()
                .title,
            "Replacement 0"
        );
        assert_eq!(
            store
                .search_programmes(&ProgrammeQuery {
                    search: "Replacement".into(),
                    ..Default::default()
                })
                .unwrap()
                .total,
            rows.len()
        );
        store.merge_programmes(&[event]).unwrap();
        assert_eq!(
            store
                .search_programmes(&ProgrammeQuery {
                    search: "Cached".into(),
                    ..Default::default()
                })
                .unwrap()
                .total,
            1
        );
    }
    #[test]
    fn empty_guide_preserves_cached_programmes_and_search() {
        let mut store = Store::open(":memory:").unwrap();
        store.replace_channels(&channels(), 100).unwrap();
        let event = Programme {
            channel_id: "a".into(),
            title: "News".into(),
            description: String::new(),
            start: 100,
            end: 200,
            category: String::new(),
        };
        store.replace_programmes(&[event], 100).unwrap();
        assert!(store.replace_programmes(&[], 150).is_err());
        assert_eq!(
            store.metadata("guide_updated").unwrap().as_deref(),
            Some("100")
        );
        assert_eq!(
            store
                .search_programmes(&ProgrammeQuery {
                    search: "News".into(),
                    ..Default::default()
                })
                .unwrap()
                .total,
            1
        );
    }
    #[test]
    fn programme_index_backfills_cached_guides_and_survives_restart() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("library.db");
        {
            let mut store = Store::open(&path).unwrap();
            store.replace_channels(&channels(), 0).unwrap();
            store
                .replace_programmes(
                    &[Programme {
                        channel_id: "a".into(),
                        title: "Café News".into(),
                        description: "".into(),
                        category: "".into(),
                        start: 100,
                        end: 200,
                    }],
                    0,
                )
                .unwrap();
            // Simulate the 0.5 cache before the search index existed.
            store.connection.execute_batch("DROP TRIGGER programme_search_insert; DROP TRIGGER programme_search_update; DROP TRIGGER programme_search_delete; DROP TABLE programme_search; DELETE FROM metadata WHERE key='programme_search';").unwrap();
        }
        for _ in 0..2 {
            let store = Store::open(&path).unwrap();
            assert_eq!(
                store
                    .search_programmes(&ProgrammeQuery {
                        search: "CAFE new".into(),
                        ..Default::default()
                    })
                    .unwrap()
                    .total,
                1
            );
        }
    }

    #[test]
    fn programme_search_spans_catalog_and_filters_before_paging() {
        let mut store = Store::open(":memory:").unwrap();
        let catalog: Vec<_> = (0..250)
            .map(|i| Channel {
                id: format!("c{i:03}"),
                name: format!("Channel {i:03}"),
                group: if i < 125 { "NO| Norway" } else { "SE| Sweden" }.into(),
                logo: None,
                epg_id: i.to_string(),
                stream_id: Some(i),
            })
            .collect();
        store.replace_channels(&catalog, 0).unwrap();
        let events: Vec<_> = catalog
            .iter()
            .enumerate()
            .map(|(i, c)| Programme {
                channel_id: c.id.clone(),
                title: "ÅLESUND 100%_live".into(),
                description: format!("Unique description {i:03}"),
                category: "Sports".into(),
                start: 100,
                end: 200,
            })
            .collect();
        store.replace_programmes(&events, 0).unwrap();
        let base = ProgrammeQuery {
            search: "alesund".into(),
            limit: Some(100),
            ..Default::default()
        };
        let first = store.search_programmes(&base).unwrap();
        let third = store
            .search_programmes(&ProgrammeQuery {
                offset: 200,
                ..base.clone()
            })
            .unwrap();
        assert_eq!(first.total, 250);
        assert_eq!(first.results.len(), 100);
        assert_eq!(third.results.len(), 50);
        assert_eq!(third.results[0].channel.channel.id, "c200");
        for term in ["100%_", "unique description 249", "SPORTS"] {
            assert!(!store
                .search_programmes(&ProgrammeQuery {
                    search: term.into(),
                    ..Default::default()
                })
                .unwrap()
                .results
                .is_empty());
        }
        store.favorite("c249", true).unwrap();
        let filtered = ProgrammeQuery {
            country: Some("se".into()),
            group: Some("SE| Sweden".into()),
            favorites_only: true,
            from: Some(150),
            until: Some(151),
            ..base.clone()
        };
        let result = store.search_programmes(&filtered).unwrap();
        assert_eq!(result.total, 1);
        assert_eq!(result.results[0].channel.channel.id, "c249");
        assert!(result.results[0].channel.favorite);
        assert_eq!(
            store
                .search_programmes(&ProgrammeQuery {
                    from: Some(200),
                    ..filtered.clone()
                })
                .unwrap()
                .total,
            0
        );
        assert_eq!(
            store
                .search_programmes(&ProgrammeQuery {
                    until: Some(100),
                    ..filtered.clone()
                })
                .unwrap()
                .total,
            0
        );
        assert_eq!(
            store
                .search_programmes(&ProgrammeQuery {
                    country: Some("no".into()),
                    ..filtered
                })
                .unwrap()
                .total,
            0
        );
        for term in ["\"", "OR", "*", "title:news", "%"] {
            store
                .search_programmes(&ProgrammeQuery {
                    search: term.into(),
                    ..Default::default()
                })
                .unwrap();
        }
        let mut edited = events[0].clone();
        edited.title = "Updated title".into();
        edited.description = "Replacement description".into();
        store.replace_programmes(&[edited.clone()], 0).unwrap();
        assert_eq!(store.search_programmes(&base).unwrap().total, 0);
        assert_eq!(
            store
                .search_programmes(&ProgrammeQuery {
                    search: "updat titl".into(),
                    ..Default::default()
                })
                .unwrap()
                .total,
            1
        );
        edited.description = "Merged content".into();
        store.merge_programmes(&[edited]).unwrap();
        assert_eq!(
            store
                .search_programmes(&ProgrammeQuery {
                    search: "merged".into(),
                    ..Default::default()
                })
                .unwrap()
                .total,
            1
        );
        store.replace_programmes(&events, 0).unwrap();
        store.replace_channels(&catalog[..1], 0).unwrap();
        assert_eq!(
            store.search_programmes(&base).unwrap().total,
            1,
            "Orphaned guide data must not return channels removed from the library"
        );
    }

    #[test]
    fn restart_favourites_history_unicode_search_and_literal_wildcards() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("library.db");
        {
            let mut store = Store::open(&path).unwrap();
            store.replace_channels(&channels(), 10).unwrap();
            store.favorite("a", true).unwrap();
            store.watched("a", 20).unwrap();
        }
        let mut store = Store::open(&path).unwrap();
        for needle in ["ÅLESUND", "100%_"] {
            let result = store
                .list(
                    &ChannelQuery {
                        search: needle.into(),
                        ..Default::default()
                    },
                    100,
                )
                .unwrap();
            assert_eq!(result.total, 1);
            assert!(result.channels[0].favorite);
            assert_eq!(result.channels[0].last_watched, Some(20));
        }
        store.replace_channels(&channels(), 30).unwrap();
        assert_eq!(
            store
                .list(
                    &ChannelQuery {
                        favorites_only: true,
                        ..Default::default()
                    },
                    100
                )
                .unwrap()
                .total,
            1
        );
        assert!(store.replace_channels(&[], 40).is_err());
        assert_eq!(store.channel_count().unwrap(), 2);
    }
    #[test]
    fn countries_filter_before_paging_and_sort_across_all_groups() {
        let mut store = Store::open(":memory:").unwrap();
        let catalog: Vec<_> = [
            ("z", "Zulu", "AL| ALBANIA SPORTS"),
            ("b", "Bravo", "AL| ALBANIA"),
            ("a", "Álpha", "AL| ALBANIA SPORTS"),
            ("g", "Other", "AR| BEIN SPORTS"),
            ("d", "Outside", "AR| ALGERIA"),
        ]
        .into_iter()
        .map(|(id, name, group)| Channel {
            id: id.into(),
            name: name.into(),
            group: group.into(),
            logo: None,
            epg_id: id.into(),
            stream_id: None,
        })
        .collect();
        store.replace_channels(&catalog, 10).unwrap();
        let countries = store.countries().unwrap();
        let albania = countries.iter().find(|c| c.code == "al").unwrap();
        assert_eq!((albania.count, albania.groups.len()), (3, 2));
        assert_eq!(
            countries.iter().map(|c| c.count).sum::<usize>(),
            catalog.len()
        );
        let mut query = ChannelQuery {
            country: Some("al".into()),
            alphabetical: true,
            limit: Some(2),
            ..Default::default()
        };
        let page = store.list(&query, 100).unwrap();
        assert_eq!(page.total, 3);
        assert_eq!(
            page.channels
                .iter()
                .map(|c| c.channel.id.as_str())
                .collect::<Vec<_>>(),
            ["a", "b"]
        );
        query.offset = 2;
        assert_eq!(store.list(&query, 100).unwrap().channels[0].channel.id, "z");
        query.offset = 0;
        query.group = Some("AR| ALGERIA".into());
        assert_eq!(store.list(&query, 100).unwrap().total, 0);
        query.group = None;
        query.search = "ALPHA".into();
        // Existing search keeps its documented accent-sensitive behavior.
        assert_eq!(store.list(&query, 100).unwrap().total, 0);
        query.search = "Bravo".into();
        assert_eq!(store.list(&query, 100).unwrap().total, 1);
        store.favorite("b", true).unwrap();
        query.search.clear();
        query.favorites_only = true;
        assert_eq!(store.list(&query, 100).unwrap().total, 1);
        query.country = Some("zz".into());
        query.favorites_only = false;
        assert_eq!(store.list(&query, 100).unwrap().channels[0].channel.id, "g");
    }
    #[test]
    fn country_favorites_survive_restart_refresh_and_cached_library_upgrade() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("library.db");
        {
            let mut store = Store::open(&path).unwrap();
            let mut catalog = channels();
            catalog[0].group = "Norway".into();
            catalog[1].group = "Albania".into();
            store.replace_channels(&catalog, 10).unwrap();
            store.favorite_country("no", true).unwrap();
            store.replace_channels(&catalog, 20).unwrap();
            assert_eq!(store.countries().unwrap()[0].code, "no");
            // Emulate a pre-countries cache without replacing channel/history data.
            store.connection.execute_batch("DROP TABLE country_groups; DROP TABLE channel_sort; DELETE FROM metadata WHERE key='country_mapping'; PRAGMA user_version=1;").unwrap();
        }
        let store = Store::open(path).unwrap();
        assert_eq!(store.channel_count().unwrap(), 2);
        let country = &store.countries().unwrap()[0];
        assert_eq!(country.code, "no");
        assert!(country.favorite);
        assert_eq!(
            store
                .list(
                    &ChannelQuery {
                        country: Some("no".into()),
                        ..Default::default()
                    },
                    100
                )
                .unwrap()
                .total,
            1
        );
        store.favorite_country("no", false).unwrap();
        assert_eq!(store.countries().unwrap()[0].code, "al");
        assert!(store.favorite_country("invalid", true).is_err());
    }
    #[test]
    fn programme_boundaries_and_duplicate_imports() {
        let mut store = Store::open(":memory:").unwrap();
        store.replace_channels(&channels(), 10).unwrap();
        let p = Programme {
            channel_id: "a".into(),
            title: "Now".into(),
            description: String::new(),
            start: 100,
            end: 200,
            category: String::new(),
        };
        store.replace_programmes(&[p.clone(), p], 100).unwrap();
        assert_eq!(store.programme_count().unwrap(), 1);
        assert!(
            store.list(&ChannelQuery::default(), 100).unwrap().channels[0]
                .now
                .is_some()
        );
        assert!(
            store.list(&ChannelQuery::default(), 200).unwrap().channels[0]
                .now
                .is_none()
        );
        assert!(store.favorite("missing", true).is_err());
    }
    #[test]
    fn failed_import_rolls_back_previous_snapshot() {
        let mut store = Store::open(":memory:").unwrap();
        store.replace_channels(&channels(), 10).unwrap();
        let duplicate = channels()[0].clone();
        assert!(store
            .replace_channels(&[duplicate.clone(), duplicate], 20)
            .is_err());
        assert_eq!(store.channel_count().unwrap(), 2);
        assert_eq!(
            store.metadata("channels_updated").unwrap().as_deref(),
            Some("10")
        );
    }
    #[test]
    fn account_catalog_and_guide_switch_commit_atomically() {
        let mut store = Store::open(":memory:").unwrap();
        store.replace_catalog(&channels(), 10, "account-a").unwrap();
        let programme = Programme {
            channel_id: "a".into(),
            title: "Old guide".into(),
            description: String::new(),
            start: 10,
            end: 100,
            category: String::new(),
        };
        store.replace_programmes(&[programme], 10).unwrap();
        let duplicate = channels()[0].clone();
        assert!(store
            .replace_catalog(&[duplicate.clone(), duplicate], 20, "account-b")
            .is_err());
        assert_eq!(
            store.metadata("namespace").unwrap().as_deref(),
            Some("account-a")
        );
        assert_eq!(store.programme_count().unwrap(), 1);
        store.replace_catalog(&channels(), 30, "account-b").unwrap();
        assert_eq!(
            store.metadata("namespace").unwrap().as_deref(),
            Some("account-b")
        );
        assert_eq!(store.programme_count().unwrap(), 0);
        assert_eq!(store.metadata("guide_updated").unwrap(), None);
    }
}
