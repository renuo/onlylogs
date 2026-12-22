# Changelog



- **Live mode scrolls through the whole file.** It only showed the last 10 KB and what was written since. Scrolling up
  now loads older lines and scrolling down loads newer ones, from a new `lines` endpoint that checks
  `authorize_log_file` like the saved queries do. The browser keeps about 10,000 lines or 4 MB at a time. With a query,
  live mode still only follows new lines, and offers to search the whole file when you scroll to the top.
- **Scrolling up pauses live mode instead of fighting autoscroll.** A button leads back and says when there are new
  lines. Scrolling to the end resumes following too, unless you switched autoscroll off.
- **`Home` and `End` jump to the start of the file and back to following** in live mode, and so do `g` and `G`.
- **A lost connection no longer repeats or skips lines.** Without a query, live mode resumes where it stopped, or
  starts over at the end when more than 1 MB was missed.
- **Live mode shows the first lines right away** instead of after half a second. A line longer than 256 KB is cut off
  there.

## 0.15.0

- **Security: a search filter that starts with `-` no longer reaches grep as options.** Without ripgrep,
  `super_grep` passed the filter to grep as its first argument, so `-rvf` made grep print every file under the
  working directory (`config/master.key`, `.env`) to anyone who can open the viewer. The filter now goes after
  `-e`. Apps with ripgrep were not affected.
- **A search no longer stops at a binary byte.** A NUL byte anywhere in a log file made ripgrep take the file for
  binary and silently return only the matches before it; plain grep returned "Binary file matches" instead of the
  lines. Both engines now read every file as text (`--text`, `-a`), and bytes that are not valid UTF-8 come back
  replaced.
- **The sidecar no longer prints every batch to stdout.** It shares Puma's stdout, where `SocketLogger` already
  writes each line, so every log line came out twice.
- **`authorize_log_file` now also guards the file list and the download.** The hook was only checked by the saved
  queries, so a user it refused still saw every allowed file in the dropdown and could open or download it. The
  dropdown now lists only the files the hook allows, and opening or downloading another one answers `403`.
- **The viewer no longer opens a file `authorize_log_file` refuses.** When the hook allowed no file, the viewer
  fell back to the default log file without the hook and streamed it. It now shows "No log files you can open.".
  This also replaces the `500` when no log file exists.

## 0.14.0

- **Searches can return what a pattern captured.** `Onlylogs::Grep.grep` takes `captures:`, which treats the
  pattern as a regular expression and adds `captures:` to each match: one entry per group, or the whole match when
  the pattern has none. The engine finds the line and Ruby reads the groups back from it, with colour codes
  stripped, so a pattern the two read differently yields `nil` there. A pattern Ruby cannot compile raises
  `Onlylogs::Grep::PatternError` before the search starts. Context lines carry no captures.

## 0.13.0

- **Searches can return context.** `Onlylogs::Grep.grep` takes `context:`, the number of lines before and after
  each match to return, like `grep -C`. Context lines carry `context: true` and their own byte offset, never reach
  outside the byte window, and do not count towards `max_matches`. It needs ripgrep and is ignored with plain grep.

- **Boots in apps that don't load every Rails framework.** Apps that only use the loggers crashed at boot with eager
  loading on (production, Solid Queue workers) when they did not load Action Cable, Active Record or an asset
  pipeline. The engine's `app/` code is now loaded on first use of the viewer instead of at boot, `sqlite_shards` is
  only required by the saved searches, and the assets initializer is skipped without Propshaft or Sprockets. The
  unused `Onlylogs::ApplicationJob` is gone.

## 0.12.0

- **Searches can be saved.** The star in the query field saves the current query with its Regexp and Ignore case
  settings. The list next to it shows the saved searches, marks the one you are on, flags it as edited once you change
  the query, and renames or deletes in place. Control/Alt + F opens the star. Saved searches are shared by everybody
  who opens the same log file: they live in a small SQLite database in a hidden folder next to the log file
  (`log/.onlylogs/queries.sqlite3`), handled by the new [sqlite_shards](https://github.com/renuo/sqlite_shards) gem.
  `config.database_dir` changes the folder name, `".onlylogs"` by default.
  **Upgrade note:** the gem now depends on `sqlite3` and `sqlite_shards`, and the folder must be writable. In Docker,
  keep it on a volume, like the logs.

- **Files can be authorized per user.** `config.authorize_log_file` takes a block that runs inside the controller with
  the file path, so it can use the host's `current_user`; a falsy result refuses the file. The viewer's own endpoints
  (the saved searches) ask it before touching a file. With `config.viewer_parent_controller` those endpoints inherit
  from a different controller than the rest of the engine, for hosts that show the viewer to more people than the
  engine's own pages.

- **Text selection survives live mode.** Selected text in the log viewer used to be lost on every batch of new lines.
  It stays selected now, comes back when you scroll away and return, and the Search popup follows the selected text.

- **`HttpLogger` is fire and forget by default.** The on-disk spool that kept undeliverable
  batches and replayed them after an outage was on by default and wrote under `tmp/onlylogs/spool`,
  while the README promised that nothing is written to disk. It is opt-in now: unless
  `ONLYLOGS_SPOOL_ENABLED` is `true`, a batch the drain does not accept within the timeouts is
  lost. `ONLYLOGS_SPOOL_DIR` still says where the spool lives, `tmp/onlylogs/spool` by default.
  **Upgrade note:** this changes behaviour. Apps that relied on the old default lose the outage buffering until they
  set `ONLYLOGS_SPOOL_ENABLED=true` (also `1`, `yes`, `on`; any other value warns and leaves it off). Setting only
  `ONLYLOGS_SPOOL_DIR` or passing only `spool_dir:` no longer enables the spool, and an empty `ONLYLOGS_SPOOL_DIR` is
  no longer how to disable it.
- **Matches are highlighted.** What the query matched is marked on every line, in search and in live mode, honouring
  Regexp and Ignore case. The query is re-compiled as a JavaScript RegExp in the browser; ripgrep syntax JavaScript
  does not understand leaves the lines unmarked. Moving the keyboard cursor scrolls sideways to the match of the line
  when it is past the edge of the pane.

- **The viewer can be driven from the keyboard.** Holding Control (macOS) or Alt (Windows, Linux) shows a letter on
  every toolbar control, and modifier + letter triggers it, also while typing a query. Option is not used on a Mac
  because it types characters regexes need (`@`, `|`, `[` on a Swiss layout); Ctrl+Alt (AltGr) is ignored for the
  same reason. The log lines have a line cursor: arrows or `j`/`k`, PageUp/PageDown, Home/End; `←`/`→` select words
  of the line and `Enter` searches the selection or shows the lines around the current one, landing the cursor on
  that line. `y` copies the line, `/` focuses the query, `?` lists every shortcut. Host apps can add letters to their
  own controls with `data-onlylogs-shortcut`. The single-key `l`, `s` and `a` shortcuts are gone; they are
  modifier + L, S and A now.

- **Searches can ignore case.** `Grep.grep`, `Grep.search_command` and `Grep.match_line?` accept
  `case_sensitive: false`, which passes the new `--case-insensitive` flag to `bin/super_ripgrep` and
  `bin/super_grep`. It works in literal and regexp mode. The default stays case-sensitive. The
  scripts run under `LC_ALL=C`, where ripgrep still folds Unicode but grep folds ASCII only: `error`
  finds `ERROR` with both engines, `über` finds `Über` only with ripgrep. `match_line?` folds
  Unicode, like ripgrep. The viewer has an "Ignore case" checkbox next to "Regexp", for live and
  search mode, kept in the URL as `case_insensitive=true`.
- **"Show around this line" works near the end of the file.** The range slider snapped both
  handles to the file end when they were within 2% of it, so opening the context of a match in
  the last stretch of a file collapsed the window to zero bytes and rendered nothing. Only the end
  handle snaps now.

## 0.11.0

- **A live tail notices when its file is rotated.** The follower used to go silent for good once
  the file under the name was replaced (rename rotation) or made smaller than what it had already
  read (copytruncate). It now stops, and the viewer shows "The file was rotated" with a Reload
  button that reopens the file at its current tail.
- **Live mode can be switched off per file.** The `log_container` partial accepts
  `live_enabled: false`, which removes the live/search switch and opens the viewer in search mode.
  Meant for files nothing writes to any more, such as rotated or archived logs, where following
  the file makes no sense. Presentation only: the WebSocket is not restricted.
- **`HttpLogger` validates its configuration instead of trusting it.** A non-numeric or zero
  `ONLYLOGS_OPEN_TIMEOUT` used to become `0`, which Net::HTTP reads as "no timeout", so the sender
  could block on connect forever; an `ONLYLOGS_MAX_BATCH_BYTES` smaller than the truncation marker
  made every oversized line raise; a malformed `ONLYLOGS_DRAIN_URL` raised from `production.rb` and
  prevented the app from booting. Numbers that are not positive (or a batch cap that cannot hold
  the marker) now fall back to their default with a warning, and a drain URL that is not `http(s)`
  or has no host falls back to local-only logging with a warning.

## 0.10.0

- **`HttpLogger` no longer burns a CPU core and stalls every request.** The sender thread polled
  its queue in a tight loop whenever a partial batch waited for `flush_interval`, holding the GVL for
  up to 0.5 s per request regardless of the drain's health; it now blocks on the queue.
  `Rails.logger.flush`, which Rails calls after every request, no longer performs the HTTP delivery
  or spool writes on the request thread: it is the tag reset it inherits, and when to ship is the
  sender's decision alone (every 100 lines or 0.5 s). `close` stays synchronous.
- The spool keeps an in-memory byte ledger instead of listing and stat-ing every file on each write.
- **`HttpLogger` now works in forked processes (Puma cluster mode, `fork_worker`).** The logger is
  built in the Puma master and inherited by the workers, but threads do not survive a fork: every
  worker logged into a queue nobody read and, once it was full, dropped every line silently. The
  first write in a new process now rebuilds the queue, the keep-alive connection (previously shared
  with the siblings) and the spool token (previously identical across workers, so their batches
  overwrote each other) and starts a sender for that process.
- **The sender thread can no longer die.** Its own diagnostics on `$stderr` could raise (closed pipe,
  detached tty) from inside an error path, ending the thread for good; they never raise now, every
  loop iteration is rescued, and should the thread die anyway the next write restarts it.
- `bin/fake_drain` and `bin/fake_app` simulate a drain outage locally and show what it does to the
  app.
- **`HttpLogger` no longer retries batches the drain will never accept.** Every non-2xx used to be
  treated alike: a batch answered with 404 (unknown token), 403 (paused project) or 413 was spooled
  and, since replay stopped at the first failure, sat at the head of the spool blocking everything
  behind it until 128 MB of newer logs had been evicted. Now a 4xx drops the batch with one warning
  per cooldown period (and deletes it on replay), 429 pauses the sender for `Retry-After` and keeps
  the batch, and only 5xx, timeouts and connection errors count as an outage. Batch bodies and single
  lines are capped at `ONLYLOGS_MAX_BATCH_BYTES` (1 MB), so a 413 cannot happen by construction.
- **Recovery no longer floods the drain nor drops the live logs.** After an outage the spool was
  replayed in full, at full speed, before the sender returned to the live queue, which overflowed
  meanwhile; every client did so at the same moment. The backlog is now replayed one file per live
  batch (continuously while the app is idle), and the circuit cooldown is jittered between 0.5x
  and 1.5x so clients do not retry in lockstep.

## 0.9.0

- **Every search is instrumented** as `search.onlylogs`. 
  Subscribe to record whatever your application wants recorded.
- **Viewer searches are now bounded.** A filtered search from the log viewer ran with no ceiling at
  all. It now stops at `config.search_timeout`, in seconds, default is 120.

## 0.8.0

- **Searching a byte range is now faster.**
- **Fixed windowed searches silently returning fewer matches than the file held.** The block count
  ignored the offset the read started from, so a window ending shortly before a block boundary came
  up short with no error and no indication of truncation. A 32,767 line window returned 24,956 lines.
- Kill the search subprocess and its whole pipeline when a search is abandoned. A timeout, a `break`
  out of the block or an exception now stops the work instead of blocking on `close` until the child
  finished scanning the file.
- `Onlylogs::Grep.grep` and `Onlylogs::File#grep` accept a `timeout:` in seconds and raise
  `Onlylogs::Grep::TimeoutError` (a `Timeout::Error`) when a search runs past it. It defaults to
  `nil`, meaning no deadline. The deadline is enforced by `timeout(1)`; without GNU coreutils the
  argument is ignored and only the caller's own deadline applies.
- Reject non-numeric `--start-position`/`--end-position` in the search scripts before they reach
  shell arithmetic expansion, which evaluates its contents as an expression.

## 0.7.0

- Fix wrong level filtering.

## 0.6.0

- Vendor clusterize.js.
- Set a maximum number of lines displayed in live mode.
- Introduce a Range slider.

## 0.5.4

- Use `--no-mmap` option to reduce memory allocation.

## 0.5.3

- Reuse Http connection.
- `HttpLogger` can now buffer undeliverable batches to disk and replay them when the drain.
  recovers (and on the next boot), so a transient outage or a restart no longer loses logs.
- `HttpLogger` now treats a non-2xx response as a failed delivery.
- `HttpLogger` now accepts a drain URL without a path (e.g. `https://onlylogs.io`) and forwards any query string, instead of failing every send.

## 0.5.2

- `HttpLogger` now falls back to logging locally when `ONLYLOGS_DRAIN_URL` is not set, instead of silently dropping all log lines.

## 0.5.1

- Update URL parameters when updating the filter and regexp so that they are copy-pastable.

## 0.5.1

- Introduce logwriter for development purposes.
- Persist URL Options.
- Fix text highlighting in live mode.

## 0.5.0

- Add file download button next to log file selector.

## 0.4.5

- Fix compatibility with lograge.

## 0.4.4

- Remove favicons.
- Use HttpLogger in dummy app.
- Remove line numbers.

## 0.4.3

- Fix file switcher in apps with strict CSP rules.

## 0.4.2

- Avoid loops in the SocketLogger and improve the documentation.

## 0.4.1

- Remove the logo from the log viewer.

## 0.4.0

### Breaking Changes

- Renamed `config.allowed_files` to `config.log_file_patterns`.
- Renamed `Onlylogs.allowed_file_path?` to `Onlylogs.file_path_permitted?`.

### Features

- Added the possibility to view more files from the log viewer.

## 0.3.1

- Fix Deadlock bug in SocketLogger.

## 0.3.0
 
- Added denylist configuration for the formatter: an array of regular expressions to exclude matching log lines.

## 0.2.2

- Support for running without importmaps.
