module main

import config
import veb

struct LangStat {
	id                 int    @[primary; sql: serial]
	repo_id            int    @[unique: 'langstat']
	name               string @[unique: 'langstat']
	lines_count        int
	pct                int // out of 1000
	color              string
	classifier_version int
}

const min_lang_summary_pct = 5 // pct is stored in tenths of a percent, so 5 is 0.5%.
const lang_stat_classifier_version = 1

pub fn (l &LangStat) pct_html() veb.RawHtml {
	x := f64(l.pct) / 10.0
	sloc := if l.lines_count < 1000 {
		l.lines_count.str()
	} else {
		(l.lines_count / 1000).str() + 'k'
	}

	return '<span>${x}%</span> <span class=lang-stat-loc>${sloc} loc</span>'
}

pub fn (app App) find_repo_lang_stats(repo_id int) []LangStat {
	stats := sql app.db {
		select from LangStat where repo_id == repo_id order by pct desc
	} or { return []LangStat{} }
	return stats.filter(it.pct >= min_lang_summary_pct)
}

fn (mut app App) replace_repo_lang_stats(repo_id int, stats []LangStat) ! {
	mut tx := db_begin_transaction(mut app.db)!
	mut committed := false
	defer {
		if !committed {
			tx.rollback() or {}
		}
	}
	sql tx {
		delete from LangStat where repo_id == repo_id
	}!
	for stat in stats {
		sql tx {
			insert stat into LangStat
		}!
	}
	tx.commit()!
	committed = true
}

fn bg_refresh_legacy_cpp_lang_stats(conf config.Config) {
	mut app := &App{
		db:     connect_db(conf) or {
			eprintln('Could not open database to refresh language statistics: ${err}')
			return
		}
		config: conf
	}
	defer {
		app.db.close() or {}
	}
	app.refresh_legacy_cpp_lang_stats() or { eprintln('Could not refresh language statistics: ${err}') }
}

fn (mut app App) refresh_legacy_cpp_lang_stats() ! {
	version := lang_stat_classifier_version
	mut last_repo_id := 0
	for {
		legacy := sql app.db {
			select from LangStat where name == 'C++' && classifier_version < version
			&& repo_id > last_repo_id order by repo_id limit 100
		}!
		if legacy.len == 0 {
			return
		}
		for stat in legacy {
			repo := app.find_repo_by_id(stat.repo_id) or { continue }
			repo.analyze_lang(mut app) or {
				eprintln('Could not refresh language statistics for repo ${repo.id}: ${err}')
			}
		}
		last_repo_id = legacy.last().repo_id
	}
}
