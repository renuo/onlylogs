import { Controller } from "@hotwired/stimulus";
import { createConsumer } from "@rails/actioncable";

const MAX_WINDOW_ROWS = 10_000;
const MAX_WINDOW_BYTES = 4 * 1024 * 1024;
const LOAD_AHEAD_SCREENS = 6;
const END_CHECK_INTERVAL = 500;
const RETRY_DELAY = 2_000;

export default class LogStreamerController extends Controller {
  static values = {
    filePath: { type: String },
    linesUrl: { type: String },
    autoScroll: { type: Boolean, default: true },
    filter: { type: String, default: '' },
    mode: { type: String, default: 'live' },
    // false for a file nothing writes to any more: the viewer only searches, never tails.
    liveEnabled: { type: Boolean, default: true },
    regexpMode: { type: Boolean, default: false },
    caseInsensitive: { type: Boolean, default: false },
    fileSize: { type: Number, default: 0 },
    startPosition: { type: Number, default: 0 },
    endPosition: { type: Number, default: 0 }
  };

  static targets = ["logLines", "filterInput", "results", "liveButton", "searchButton", "message", "regexpMode", "caseInsensitive", "websocketStatus", "stopButton", "clearButton", "autoscroll", "rangeSliderContainer", "startSlider", "endSlider", "searchPlaceholder", "returnButton", "filterHint"];

  // When the current live query started, so "0 matches" can say since when.
  #liveFilterStartedAt = null;

  // The part of the file that is loaded in an unfiltered live view:
  // { start, end, floor, inode }. #offsets has the byte offset of every row.
  #window = null;
  #offsets = [];
  // Scrolled back: live lines are not added, the window moves with the scrolling instead.
  #detached = false;
  // Autoscroll went off by scrolling up, and comes back at the end.
  #autoscrollPaused = false;
  // False once the user has switched autoscroll off: reaching the end leaves it off then.
  #followAtEnd = true;
  #newLines = false;
  #scrolledToTop = false;
  // Until live_started arrives, live lines still belong to the previous position.
  #starting = false;
  #returning = false;
  // A view that was just opened starts at the end, with or without autoscroll.
  #opening = false;
  #liveFiltered = false;
  #liveEnd = 0;
  #request = null;
  #waitUntil = 0;
  #lastScrollTop = 0;
  #scrollDirection = 'up';
  #pendingShift = null;

  connect() {
    this.consumer = createConsumer();

    this.subscription = null;
    this.isRunning = false;
    this.reconnectTimeout = null;
    this.isSearchFinished = true;
    this.historyUpdateTimeout = null;
    this.contextLineHighlighted = false;

    // Initialize clusterize
    this.clusterize = null;
    this.#initializeClusterize();

    this.#updateWebsocketStatus('disconnected');

    // Restore state from URL params if present
    this.#restoreStateFromUrl();

    // Listen for browser back/forward button clicks
    window.addEventListener('popstate', () => {
      this.#restoreStateFromUrl();
      this.reconnectWithNewMode();
    });

    this.start();
    this.scroll();
  }

  disconnect() {
    this.stop();
    this.#request?.abort();

    // Clear any pending reconnect timeout
    if (this.reconnectTimeout) {
      clearTimeout(this.reconnectTimeout);
      this.reconnectTimeout = null;
    }

    // Destroy clusterize instance
    if (this.clusterize) {
      this.clusterize.destroy();
      this.clusterize = null;
    }
  }

  start() {
    if (this.isRunning) {
      return;
    }

    this.isRunning = true;
    this.#createSubscription();
  }

  stop() {
    if (!this.isRunning) {
      return;
    }

    this.isRunning = false;

    if (this.subscription) {
      this.stopSearch();
      this.subscription.unsubscribe();
      this.subscription = null;
    }
  }

  reset() {
    this.stop();
    this.clear();
    this.#reinitializeClusterize();
    this.start();
  }

  clear() {
    this.#closeWindow();
    this.clusterize.clear();
    this.#lastScrollTop = this.logLinesTarget.scrollTop;
    this.#updateResultsDisplay();
    this.dispatch("cleared");
  }

  toggleAutoScroll() {
    this.autoScrollValue = !this.autoScrollValue;
    this.#autoscrollPaused = false;
    this.#followAtEnd = this.autoScrollValue;
    this.#updateUrlParam('autoscroll', this.autoScrollValue ? null : 'false');
    if (this.autoScrollValue && this.#detached) return this.#returnToLive();

    this.scroll();
    this.#syncReturnButton();
  }

  goToLive() {
    this.#autoscrollPaused = false;
    this.#followAtEnd = true;
    this.autoScrollValue = this.autoscrollTarget.checked = true;
    if (new URLSearchParams(window.location.search).has('autoscroll')) this.#updateUrlParam('autoscroll', null);
    if (this.#detached) return this.#returnToLive();

    this.scroll();
    this.#syncReturnButton();
  }

  trackScroll() {
    const lines = this.logLinesTarget;
    const delta = lines.scrollTop - this.#lastScrollTop;
    this.#lastScrollTop = lines.scrollTop;
    if (!this.isLiveMode() || delta === 0) return;

    this.#opening = false;
    this.#scrollDirection = delta < 0 ? 'up' : 'down';
    this.#scrolledToTop = delta < 0 && lines.scrollTop <= 2;
    this.#syncFilterHint();
    if (delta < 0 && this.#pixelsBelow() > 2) {
      this.#pauseAutoscroll();
      this.#returning = false;
      this.#detach();
      this.#syncReturnButton();
    } else if (delta > 0 && this.#pixelsBelow() <= 2) {
      this.#reachEnd();
    }
    this.#loadAhead();
  }

  jumpToStart(event) {
    if (!this.#window || this.#window.start === 0) return;

    event.preventDefault();
    this.#jumpTo(0);
  }

  jumpToEnd(event) {
    if (!this.isLiveMode()) return;

    event.preventDefault();
    this.goToLive();
  }

  #jumpTo(offset) {
    this.#pauseAutoscroll();
    this.#returning = false;
    this.#detach();
    this.#request?.abort();
    this.#loadPage('after', offset, page => {
      this.#replaceLines(page);
      this.dispatch("jumped");
    });
  }

  #replaceLines(page) {
    this.#offsets = [];
    this.clusterize.clear();
    this.dispatch("cleared");

    Object.assign(this.#window, { start: page.start_offset, floor: 0 });
    this.#addBelow(page.lines, page.end_offset);
    this.logLinesTarget.scrollTop = 0;
    this.#lastScrollTop = 0;
    this.#scrollDirection = 'up';
    this.#waitUntil = 0;
    this.#updateResultsDisplay();
    this.#fill();
  }

  #syncFilterHint() {
    if (!this.hasFilterHintTarget) return;

    this.filterHintTarget.hidden = !(this.isLiveMode() && this.#liveFiltered && this.#scrolledToTop);
  }

  #reachEnd() {
    if (!this.#followAtEnd || this.#returning) return;

    const shownAll = !this.#detached || this.#window.end >= this.#liveEnd;
    if (shownAll && (this.#detached || this.#autoscrollPaused)) this.goToLive();
  }

  #syncReturnButton() {
    if (!this.hasReturnButtonTarget) return;

    this.returnButtonTarget.hidden = !this.isLiveMode() || !(this.#detached || this.#autoscrollPaused);
    this.returnButtonTarget.textContent = this.#newLines ? 'New lines ↓' : 'Back to live ↓';
  }

  pauseForSelection() {
    // Triggered by TextSelectionController#handleMouseDown via text-selection:start event.
    // Stopping autoscroll is enough to keep the text still under the cursor; the mode
    // is the user's to change, so selecting text must never switch it.
    if (this.autoScrollValue) {
      this.autoScrollValue = false;
      this.autoscrollTarget.checked = false;
      this.#updateUrlParam('autoscroll', 'false');
    }
  }

  toggleRegexpMode() {
    this.regexpModeValue = this.regexpModeTarget.checked;
    this.#updateUrlParam('regexp_mode', this.regexpModeValue ? 'true' : null);
    // If we have a filter applied, reconnect to apply the new regexp mode
    if (this.filterInputTarget.value && this.filterInputTarget.value.trim() !== '') {
      this.reconnectWithNewMode();
    }
  }

  toggleCaseInsensitive() {
    this.caseInsensitiveValue = this.caseInsensitiveTarget.checked;
    this.#updateUrlParam('case_insensitive', this.caseInsensitiveValue ? 'true' : null);
    if (this.filterInputTarget.value && this.filterInputTarget.value.trim() !== '') {
      this.reconnectWithNewMode();
    }
  }

  switchToLive() {
    if (this.isLiveMode() || !this.liveEnabledValue) return;

    this.#clearHighlighting();
    this.#setMode('live');
    this.clear();
    this.#setRange(0, this.fileSizeValue);
    this.#updateUrlParams({ start_position: null, end_position: null, byte_offset: null });
    this.reconnectWithNewMode();
  }

  // Leaves live mode: runs what is already typed against the whole file instead of
  // waiting for a matching line to arrive. Only the Search button moves focus to the
  // query; a search for selected text keeps it in the lines.
  switchToSearch(event) {
    if (!this.isLiveMode()) return;

    this.#clearHighlighting();
    this.#setMode('static');
    this.#setRange(0, this.fileSizeValue);
    this.#updateUrlParams({ start_position: null, end_position: null, byte_offset: null });
    this.reconnectWithNewMode();
    if (this.hasSearchButtonTarget && event?.currentTarget === this.searchButtonTarget) {
      this.filterInputTarget.focus();
    }
  }

  applyFilter() {
    const filterValue = this.filterInputTarget.value;

    // Clear byte_offset and highlighting when applying a new filter
    this.#clearHighlighting();
    this.#updateUrlParam('byte_offset', null);

    // Update visual state
    this.updateStopButtonVisibility();
    this.#updateUrlParam('filter', filterValue || null);
    this.#liveFilterStartedAt = this.isLiveMode() ? new Date() : null;
    this.#updateResultsDisplay();

    // Use the global debounced reconnection (300ms delay)
    this.reconnectWithNewMode();
  }

  currentSearch() {
    return {
      filter: this.filterInputTarget.value,
      regexpMode: this.regexpModeTarget.checked,
      caseInsensitive: this.caseInsensitiveTarget.checked
    };
  }

  applySearch({ filter, regexpMode, caseInsensitive }) {
    this.filterInputTarget.value = filter;
    this.regexpModeTarget.checked = this.regexpModeValue = regexpMode;
    this.caseInsensitiveTarget.checked = this.caseInsensitiveValue = caseInsensitive;
    this.#updateUrlParams({
      regexp_mode: regexpMode ? 'true' : null,
      case_insensitive: caseInsensitive ? 'true' : null
    });
    this.applyFilter();
  }

  isLiveMode() {
    return this.modeValue === 'live';
  }

  // The only writer of modeValue. Everything that changes the mode goes through
  // here so the switch, the URL and the toolbar layout can never disagree.
  #setMode(mode) {
    if (mode === 'live' && !this.liveEnabledValue) return;

    this.modeValue = mode;
    // Search is the only mode when live is disabled, so the URL need not say so.
    this.#updateUrlParam('mode', mode === 'live' || !this.liveEnabledValue ? null : 'static');
    this.#liveFilterStartedAt = mode === 'live' ? new Date() : null;
    this.#syncModeControls();
  }

  #syncModeControls() {
    const live = this.isLiveMode();
    this.#syncSearchPlaceholder();

    if (this.hasLiveButtonTarget) {
      this.liveButtonTarget.setAttribute('aria-pressed', live);
    }
    if (this.hasSearchButtonTarget) {
      this.searchButtonTarget.setAttribute('aria-pressed', !live);
    }

    this.filterInputTarget.placeholder = live ? 'follow lines matching…' : 'search the whole file…';
    this.#updateResultsDisplay();
  }

  scroll() {
    if (this.autoScrollValue || this.#opening) {
      this.logLinesTarget.scrollTop = this.logLinesTarget.scrollHeight;
      this.#lastScrollTop = this.logLinesTarget.scrollTop;
    }
  }

  reconnectWithNewMode() {
    // Clear any existing reconnect timeout
    if (this.reconnectTimeout) {
      clearTimeout(this.reconnectTimeout);
    }

    // Debounce reconnection to avoid multiple rapid reconnections
    this.reconnectTimeout = setTimeout(() => {
      // Soft disconnect: unsubscribe without sending stop_watcher message.
      // In live mode, we don't want "Search stopped" on every filter change.
      if (this.subscription) {
        this.subscription.unsubscribe();
        this.subscription = null;
      }
      this.isRunning = false;
      this.clear();
      this.#reinitializeClusterize();
      this.start();
      this.reconnectTimeout = null;
    }, 600);
  }

  // Clears the text only. The mode and the range belong to their own controls,
  // so an × on a text field must not quietly reach over and change them.
  clearFilter() {
    this.filterInputTarget.value = '';
    this.#clearHighlighting();
    this.updateStopButtonVisibility();
    this.#updateUrlParams({ filter: null, byte_offset: null });
    this.#liveFilterStartedAt = this.isLiveMode() ? new Date() : null;
    this.reconnectWithNewMode();
    this.filterInputTarget.focus();
  }

  stopSearch() {
    console.log("stop search");
    this.subscription.perform('stop_watcher');
  }


  handleExpandClick(e) {
    const btn = e.target.closest('.onlylogs-expand-btn');
    if (!btn) return;

    const byteOffset = parseInt(btn.getAttribute('data-byte-offset'));
    if (!byteOffset) return;

    const contextBytes = 10000;
    const start = Math.max(0, byteOffset - contextBytes);
    const end = Math.min(this.fileSizeValue, byteOffset + contextBytes);

    // Context around a line can only be read unfiltered, so the query is dropped
    // here on purpose - and the mode switch is now visible on the toolbar.
    this.filterInputTarget.value = '';
    this.#setMode('static');

    // Update URL with byte_offset and range
    this.#updateUrlParam('byte_offset', byteOffset);
    this.#updateUrlParam('filter', null);
    this.#updateUrlParam('start_position', start);
    this.#updateUrlParam('end_position', end);

    this.contextLineHighlighted = false;
    this.#setRange(start, end);
    this.reconnectWithNewMode();
  }

  clearLogs() {
    const inode = this.#window?.inode;
    this.clear();
    if (inode) this.#openWindow({ start: this.#liveEnd, floor: this.#liveEnd, inode });
    this.#hideMessage();
  }

  #highlightContextLine() {
    const target = Number(new URLSearchParams(window.location.search).get('byte_offset'));
    if (Number.isNaN(target)) return;

    this.#applyContextLineHighlight(target);

    const closestPre = this.#closestPreByByteOffset(target);

    if (closestPre) {
      this.#scrollVerticallyToCenter(closestPre);
      this.dispatch("context-line", { detail: { row: this.#rowElement(closestPre) } });
    }
  }

  #scrollVerticallyToCenter(element) {
    this.#rowElement(element).scrollIntoView({ behavior: 'smooth', block: 'center' });
  }

  #clearHighlighting() {
    this.contextLineHighlighted = false;
    this.logLinesTarget.querySelectorAll('.highlighted-context-line').forEach(el => {
      el.classList.remove('highlighted-context-line');
    });
  }

  #closestPreByByteOffset(target) {
    return [...this.logLinesTarget.querySelectorAll('pre[data-byte-offset]')]
      .reduce((closest, pre) => {
        const byteOffset = Number(pre.dataset.byteOffset);
        if (Number.isNaN(byteOffset)) return closest;

        const distance = Math.abs(byteOffset - target);
        return !closest || distance < closest.distance ? { pre, distance } : closest;
      }, null)?.pre;
  }

  #applyContextLineHighlight(target) {
    const closestPre = this.#closestPreByByteOffset(target);

    if (!closestPre) return;

    const row = this.#rowElement(closestPre);

    // Highlight target line ± 3 lines (7 lines total)
    const linesToHighlight = [];
    let current = row;

    // Add 3 previous lines
    for (let i = 0; i < 3; i++) {
      if (current.previousElementSibling) {
        current = current.previousElementSibling;
        linesToHighlight.unshift(current);
      }
    }

    // Add target line
    linesToHighlight.push(row);

    // Add 3 next lines
    current = row;
    for (let i = 0; i < 3; i++) {
      if (current.nextElementSibling) {
        current = current.nextElementSibling;
        linesToHighlight.push(current);
      }
    }

    linesToHighlight.forEach(line => line.classList.add('highlighted-context-line'));
    this.contextLineHighlighted = true;
  }

  // A row is either a bare <pre> or an expand-button wrapper <div> directly
  // under the clusterize content area. Walk up to that top-level element so the
  // highlight covers the whole line, including the "+" toggle.
  #rowElement(element) {
    let node = element;
    while (node.parentElement && !node.parentElement.classList.contains('clusterize-content')) {
      node = node.parentElement;
    }
    return node;
  }

  updateStopButtonVisibility() {
    const shouldShow = this.modeValue === 'static' && this.subscription && this.isRunning && !this.isSearchFinished;
    this.stopButtonTarget.style.display = shouldShow ? 'inline-block' : 'none';
  }

  #setRange(start, end) {
    this.startSliderTarget.value = start;
    this.endSliderTarget.value = end;

    if (this.hasRangeSliderContainerTarget) {
      this.rangeSliderContainerTarget.dispatchEvent(new CustomEvent('range-slider:refresh'));
    }
  }

  // The slider only exists in search mode, and it only ever changes the range.
  // It used to flip the mode as a side effect, which is how people ended up in
  // live mode without having asked for it.
  handleRangeUpdate(event) {
    const { start, end } = event?.detail ?? this.#currentRange();
    const isDefaultRange = this.#isFullRange(start, end);

    this.#updateUrlParams({
      start_position: isDefaultRange ? null : start,
      end_position: isDefaultRange ? null : end
    });

    // Clear byte_offset and highlighting if it falls outside the new range
    const params = new URLSearchParams(window.location.search);
    const byteOffset = parseInt(params.get('byte_offset'));
    if (!Number.isNaN(byteOffset) && (byteOffset < start || byteOffset > end)) {
      this.#updateUrlParam('byte_offset', null);
      this.#clearHighlighting();
    }

    this.reconnectWithNewMode();
  }

  resetRange() {
    this.#setRange(0, this.fileSizeValue);
    this.handleRangeUpdate();
  }

  #restoreStateFromUrl() {
    const params = new URLSearchParams(window.location.search);

    // Restore filter (clear if not present in URL)
    const filter = params.get('filter') || '';
    this.filterInputTarget.value = filter;

    // Restore autoscroll
    const autoscroll = params.get('autoscroll');
    if (autoscroll === 'false') {
      this.autoScrollValue = false;
      this.autoscrollTarget.checked = false;
    } else {
      this.autoScrollValue = true;
      this.autoscrollTarget.checked = true;
    }

    this.#followAtEnd = this.autoScrollValue;

    // Restore regexp mode
    const regexpMode = params.get('regexp_mode');
    if (regexpMode === 'true') {
      this.regexpModeValue = true;
      this.regexpModeTarget.checked = true;
    } else {
      this.regexpModeValue = false;
      this.regexpModeTarget.checked = false;
    }

    const caseInsensitive = params.get('case_insensitive') === 'true';
    this.caseInsensitiveValue = caseInsensitive;
    this.caseInsensitiveTarget.checked = caseInsensitive;

    // Restore range
    const startParam = params.get('start_position');
    const endParam = params.get('end_position');

    const start = startParam ? parseInt(startParam) : 0;
    const end = endParam ? parseInt(endParam) : this.fileSizeValue;
    this.#setRange(start, end);

    // Calculate mode: check mode param, default to live unless live is disabled
    const wantsStatic = params.get('mode') === 'static' || !this.liveEnabledValue;
    this.modeValue = wantsStatic ? 'static' : 'live';
    this.#liveFilterStartedAt = this.isLiveMode() ? new Date() : null;
    this.#syncModeControls();
  }

  /**
   * Create ActionCable subscription
   */
  #createSubscription() {
    this.subscription = this.consumer.subscriptions.create("Onlylogs::LogsChannel", {
      connected: () => {
        this.#handleConnected();
      },

      disconnected: () => {
        this.#handleDisconnected();
      },

      rejected: () => {
        this.#handleRejected();
      },

      received: (data) => {
        if (data.action === 'append_logs') {
          this.isSearchFinished = this.isLiveMode();
          this.#handleLogLines(data);
        } else if (data.action === 'live_started') {
          this.#handleLiveStarted(data);
        } else if (data.action === 'message') {
          this.#handleMessage(data.content);
        } else if (data.action === 'finish') {
          this.#handleFinish(data.content);
        } else if (data.action === 'error') {
          this.#handleError(data.content);
        }
      }
    });
  }

  /**
   * Handle successful connection
   */
  // An empty query matches every line, so running it would stream the whole file
  // back. Nothing is searched until something is typed.
  #isIdleSearch() {
    if (this.isLiveMode()) return false;
    if (this.filterInputTarget.value.trim() !== "") return false;

    // A bounded range - the slider, or the window "show around this line" opens -
    // is a read of a known slice, not an unbounded scan, so it still runs.
    const start = parseInt(this.startSliderTarget.value);
    const end = parseInt(this.endSliderTarget.value);
    return this.#isFullRange(start, end);
  }

  #syncSearchPlaceholder() {
    if (!this.hasSearchPlaceholderTarget) return;
    this.searchPlaceholderTarget.hidden = !this.#isIdleSearch();
  }

  #setConnectionState(status) {
    this.#updateWebsocketStatus(status);
    this.updateStopButtonVisibility();
  }

  #handleConnected() {
    this.#setConnectionState('connected');

    if (this.#isIdleSearch()) {
      this.isSearchFinished = true;
      this.#hideMessage();
      this.#updateResultsDisplay();
      this.updateStopButtonVisibility();
      return;
    }

    const data = {
      file_path: this.filePathValue,
      filter: this.filterInputTarget.value,
      mode: this.modeValue,
      regexp_mode: this.regexpModeValue,
      case_insensitive: this.caseInsensitiveValue
    };

    // Use range slider values if available and not at defaults
    const startSliderValue = parseInt(this.startSliderTarget.value);
    const endSliderValue = parseInt(this.endSliderTarget.value);

    if (!this.#isFullRange(startSliderValue, endSliderValue)) {
      data.start_position = startSliderValue;
      data.end_position = endSliderValue;
    } else if (this.modeValue === 'static' && this.endPositionValue > 0) {
      // Byte-offset explore window - reads a bounded range
      data.start_position = this.startPositionValue;
      data.end_position = this.endPositionValue;
    }

    this.#starting = this.isLiveMode();
    this.#liveFiltered = data.filter.trim() !== '';
    if (this.#window) {
      data.resume_from = this.#window.end;
      data.inode = this.#window.inode;
    }

    this.subscription.perform('initialize_watcher', data);

    this.updateStopButtonVisibility();
    this.#syncSearchPlaceholder();
  }

  #handleDisconnected() {
    this.#setConnectionState('disconnected');
  }

  #handleRejected() {
    this.#setConnectionState('rejected');
  }

  #handleLiveStarted({ start_offset, inode, resumed }) {
    this.#starting = false;
    if (this.#liveFiltered || !this.linesUrlValue) return;
    if (this.#detached && !this.#returning) return;

    this.#returning = false;
    if (resumed) {
      this.#detached = false;
      this.scroll();
      this.#updateResultsDisplay();
      return;
    }

    this.clear();
    this.#openWindow({ start: start_offset, inode });
    this.#loadAhead();
  }

  #returnToLive() {
    if (!this.subscription) return;

    this.#request?.abort();
    this.#request = null;
    this.#returning = true;
    this.#handleConnected();
  }

  #openWindow({ start, inode, floor = 0 }) {
    this.#window = { start, end: start, floor, inode };
    this.#liveEnd = start;
    this.#opening = true;
    this.#scrollDirection = 'up';
  }

  #closeWindow() {
    this.#request?.abort();
    this.#request = null;
    this.#waitUntil = 0;
    this.#window = null;
    this.#scrolledToTop = false;
    this.#opening = false;
    this.#offsets = [];
    this.#detached = false;
    this.#returning = false;

    if (this.#autoscrollPaused) {
      this.#autoscrollPaused = false;
      this.autoScrollValue = this.autoscrollTarget.checked = true;
    }
  }

  #pauseAutoscroll() {
    if (!this.autoScrollValue) return;

    this.#autoscrollPaused = true;
    this.#newLines = false;
    this.autoScrollValue = this.autoscrollTarget.checked = false;
  }

  #detach() {
    if (!this.#window || this.#detached) return;

    this.#detached = true;
    this.#newLines = false;
    this.#updateResultsDisplay();
  }

  #followLive(lines, endOffset) {
    this.trackScroll();
    this.#liveEnd = endOffset;
    // Without autoscroll the lines on the screen are being read, so nothing may push them out.
    if (!this.autoScrollValue && this.#isWindowFull()) this.#detach();
    if (this.#detached) {
      this.#newLines = true;
      // At the very bottom there is nothing left to scroll that would load them.
      if (this.#pixelsBelow() <= 2) this.#loadAhead();
      return;
    }

    this.#addBelow(lines, endOffset);
    this.scroll();
    this.#opening = false;
    if (this.autoScrollValue) this.#dropAbove(this.#offsets.length - this.#rowsIn(2));
    this.#fill();
  }

  #addBelow(lines, endOffset) {
    this.#offsets = this.#offsets.concat(lines.map(line => line.byte_offset));
    this.#window.end = endOffset;
    this.clusterize.append(lines.map(line => this.#renderLogLineHtml(line)));
  }

  #addAbove(lines, startOffset) {
    this.#offsets = lines.map(line => line.byte_offset).concat(this.#offsets);
    this.#window.start = startOffset;
    this.#shiftRows(lines.length, () => this.clusterize.prepend(lines.map(line => this.#renderLogLineHtml(line))));
  }

  #dropAbove(limit) {
    const { end } = this.#window;
    let count = Math.max(0, this.#offsets.length - MAX_WINDOW_ROWS);
    while (count < this.#offsets.length - 1 && end - this.#offsets[count] > MAX_WINDOW_BYTES) count++;
    count = Math.min(count, limit);
    if (count <= 0) return;

    this.#offsets = this.#offsets.slice(count);
    this.#window.start = this.#offsets[0];
    this.#shiftRows(-count, () => this.clusterize.prune(count));
  }

  #dropBelow(limit) {
    const { start } = this.#window;
    let kept = Math.min(this.#offsets.length, MAX_WINDOW_ROWS);
    while (kept > 1 && (this.#offsets[kept] ?? this.#window.end) - start > MAX_WINDOW_BYTES) kept--;
    const count = Math.min(this.#offsets.length - kept, limit);
    if (count <= 0) return;

    this.#window.end = this.#offsets[this.#offsets.length - count];
    this.#offsets = this.#offsets.slice(0, -count);
    this.#shiftRows(0, () => this.clusterize.pruneBottom(count));
    this.#detach();
  }

  #shiftRows(count, change) {
    this.#pendingShift = count;
    change();
    this.#announceShift();
    this.#lastScrollTop = this.logLinesTarget.scrollTop;
  }

  #announceShift() {
    if (this.#pendingShift === null) return;

    const count = this.#pendingShift;
    this.#pendingShift = null;
    this.dispatch("shifted", { detail: { count, pixels: count * this.clusterize.options.item_height } });
  }

  #isWindowFull() {
    return this.#offsets.length >= MAX_WINDOW_ROWS || this.#window.end - this.#window.start >= MAX_WINDOW_BYTES;
  }

  #pixelsBelow() {
    const lines = this.logLinesTarget;
    return lines.scrollHeight - lines.clientHeight - lines.scrollTop;
  }

  #rowsIn(screens) {
    return Math.ceil(screens * this.logLinesTarget.clientHeight / this.clusterize.options.item_height);
  }

  // Rows that are at least a screen away from the visible ones.
  #rowsFarFromView(pixels) {
    return Math.max(0, Math.floor((pixels - this.logLinesTarget.clientHeight) / this.clusterize.options.item_height));
  }

  // A few huge lines can reach the limit without giving anything to scroll.
  #fill() {
    const { scrollHeight, clientHeight } = this.logLinesTarget;
    if (!this.#isWindowFull() || scrollHeight < 1.5 * clientHeight) this.#loadAhead();
  }

  #loadAhead() {
    if (!this.#window || this.#starting || this.#request || Date.now() < this.#waitUntil) return;

    const { start, floor } = this.#window;
    const distance = LOAD_AHEAD_SCREENS * this.logLinesTarget.clientHeight;

    if (this.#scrollDirection === 'up') {
      if (start > floor && this.logLinesTarget.scrollTop < distance) this.#loadPage('before', start);
    } else if (this.#detached && this.#pixelsBelow() < distance) {
      this.#loadPage('after', this.#window.end);
    }
  }

  async #loadPage(direction, offset, show = page => this.#showPage(direction, page)) {
    const request = this.#request = new AbortController();
    const params = new URLSearchParams({
      log_file_path: this.filePathValue, inode: this.#window.inode, [direction]: offset
    });

    try {
      const response = await fetch(`${this.linesUrlValue}?${params}`, {
        headers: { Accept: 'application/json' }, signal: request.signal
      });
      // The watcher reports the rotation; these offsets mean nothing in the new file.
      const rotated = response.status === 409;
      if (!response.ok && !rotated) throw new Error(`HTTP ${response.status}`);
      const page = await response.json();
      if (request !== this.#request) return;

      this.trackScroll();
      this.#request = null;
      if (rotated) {
        this.#waitUntil = Infinity;
        return;
      }

      show(page);
    } catch (error) {
      if (request !== this.#request) return;

      this.#request = null;
      this.#waitUntil = Date.now() + RETRY_DELAY;
      console.error('Onlylogs: could not load more lines:', error);
    }
  }

  #showPage(direction, page) {
    if (direction === 'before') {
      this.#addAbove(page.lines, page.start_offset);
      this.#dropBelow(this.#rowsFarFromView(this.#pixelsBelow()));
      this.scroll();
    } else {
      const atBottom = this.#pixelsBelow() <= 2;
      this.#addBelow(page.lines, page.end_offset);
      this.#dropAbove(this.#rowsFarFromView(this.logLinesTarget.scrollTop));
      if (page.end_offset >= page.file_size || page.lines.length === 0) {
        this.#waitUntil = Date.now() + END_CHECK_INTERVAL;
        if (atBottom && this.#scrollDirection === 'down') this.#reachEnd();
      }
    }

    this.#updateResultsDisplay();
    this.#fill();
  }

  #handleLogLines({ lines, end_offset }) {
    const MAX_ROWS_LIVE_MODE = 150_000;
    const BATCH_REMOVE_SIZE = 50_000;

    try {
      // Append new lines to clusterize
      if (!lines || lines.length === 0) return;

      if (this.isLiveMode() && this.#starting) return;

      if (this.#window) {
        this.#followLive(lines, end_offset);
        this.#updateResultsDisplay();
        return;
      }

      if (this.#autoscrollPaused) this.#newLines = true;

      // Render JSON log lines into HTML strings
      const renderedLines = lines.map(line => this.#renderLogLineHtml(line));
      this.clusterize.append(renderedLines);

      // In live mode, prune old rows if we exceed the maximum
      if (this.isLiveMode() && this.clusterize.getRowsAmount() > MAX_ROWS_LIVE_MODE) {
        this.#shiftRows(-BATCH_REMOVE_SIZE, () => this.clusterize.prune(BATCH_REMOVE_SIZE));
      }

      // Highlight context line around byte offset if present
      const params = new URLSearchParams(window.location.search);
      if (params.has('byte_offset') && !this.contextLineHighlighted) {
        setTimeout(() => {
          this.#highlightContextLine();
          this.contextLineHighlighted = true;
        }, 100);
      }

      this.#updateResultsDisplay();
      this.scroll();

      // Update stop button visibility after processing lines
      this.updateStopButtonVisibility();

    } catch (error) {
      console.error('Error handling log lines:', error);
    }
  }

  #renderLogLineHtml(logLine) {
    // logLine is a JSON object: {content, byte_offset, show_expand_button}
    const { content, byte_offset, show_expand_button } = logLine;

    const hasOffset = byte_offset != null;

    if (hasOffset && show_expand_button) {
      return `<div style="display: flex; align-items: center;"><button class="onlylogs-expand-btn" data-byte-offset="${byte_offset}" data-action="click->log-streamer#handleExpandClick">+</button><pre data-byte-offset="${byte_offset}">${content}</pre></div>`;
    } else if (hasOffset) {
      return `<pre data-byte-offset="${byte_offset}">${content}</pre>`;
    } else {
      return `<pre>${content}</pre>`;
    }
  }

  #handleMessage(message) {
    const loadingIcon = message.endsWith('...') ? '<span class="onlylogs-spin-animation">⟳</span>' : '';
    this.messageTarget.innerHTML = message ? loadingIcon + message : '';
  }

  #handleFinish(message) {
    this.messageTarget.innerHTML = message;
    this.isSearchFinished = true;
    this.#updateResultsDisplay();
    this.updateStopButtonVisibility();
  }

  #handleError(message) {
    // Display error message with error styling
    this.messageTarget.innerHTML = `<span class="error-message">❌ ${message}</span>`;

    // Mark search as finished
    this.isSearchFinished = true;

    // Update stop button visibility (should hide it)
    this.updateStopButtonVisibility();

    // Stop the watcher
    this.stop();
  }

  #hideMessage() {
    this.messageTarget.innerHTML = '';
  }

  // Never silent: a live tail with a query that has not matched yet has to look
  // different from a search that came back empty, or the two are indistinguishable.
  #updateResultsDisplay() {
    const count = this.#formatNumber(this.clusterize.getRowsAmount());
    const hasFilter = this.filterInputTarget.value.trim() !== '';
    const results = this.resultsTarget;

    results.classList.remove('results-text--watching', 'results-text--live', 'results-text--found');

    this.#syncSearchPlaceholder();
    this.#syncReturnButton();
    this.#syncFilterHint();

    if (this.#isIdleSearch()) {
      results.textContent = 'No query';
      return;
    }

    if (!this.isLiveMode()) {
      results.textContent = `Results: ${count}`;
      if (this.isSearchFinished) results.classList.add('results-text--found');
      return;
    }

    if (hasFilter) {
      results.classList.add('results-text--watching');
      results.textContent = `⏳ watching · ${count} new since ${this.#liveFilterSinceLabel()}`;
    } else if (this.#detached) {
      results.textContent = `${count} lines loaded · live paused`;
    } else {
      results.classList.add('results-text--live');
      results.textContent = `${count} lines · live`;
    }
  }

  #liveFilterSinceLabel() {
    const since = this.#liveFilterStartedAt || new Date();
    return since.toTimeString().slice(0, 5);
  }

  #formatNumber(number) {
    return number.toString().replace(/\B(?=(\d{3})+(?!\d))/g, "'");
  }

  #updateWebsocketStatus(status) {
    if (!this.hasWebsocketStatusTarget) {
      return;
    }

    const statusElement = this.websocketStatusTarget;
    statusElement.className = `websocket-status websocket-status--${status}`;

    switch (status) {
      case 'connected':
        statusElement.innerHTML = '🟢';
        statusElement.title = 'WebSocket Connected';
        break;
      case 'disconnected':
        statusElement.innerHTML = '🔴';
        statusElement.title = 'WebSocket Disconnected';
        break;
      case 'rejected':
        statusElement.innerHTML = '🟡';
        statusElement.title = 'WebSocket Connection Rejected';
        break;
      default:
        statusElement.innerHTML = '⚪';
        statusElement.title = 'WebSocket Status Unknown';
    }
  }

  #initializeClusterize() {
    this.clusterize = new window.Clusterize({
      scrollId: 'scrollArea',
      contentId: 'contentArea',
      rows: [],
      tag: 'pre',
      rows_in_block: 50,
      blocks_in_cluster: 4,
      show_no_data_row: false,
      no_data_text: 'No log lines available',
      no_data_class: 'clusterize-no-data',
      keep_parity: true,
      callbacks: {
        clusterWillChange: () => {
          this.dispatch("rendering", { detail: { start: this.clusterize?.getRenderedStart() ?? 0 } });
          this.#announceShift();
        },
        clusterChanged: () => {
          this.dispatch("rendered", { detail: { start: this.clusterize?.getRenderedStart() ?? 0 } });

          // Re-apply highlighting when cluster changes (for virtual scrolling).
          // The byte_offset URL param is the highlight anchor for an explore window.
          // Only re-highlight if we've already done initial highlight.
          if (this.contextLineHighlighted) {
            const params = new URLSearchParams(window.location.search);
            if (params.has('byte_offset')) {
              const target = Number(params.get('byte_offset'));
              if (!Number.isNaN(target)) {
                this.#applyContextLineHighlight(target);
              }
            }
          }
        }
      }
    });
  }

  #reinitializeClusterize() {
    this.clusterize.destroy();
    this.clusterize = null;
    this.#initializeClusterize();
  }

  #updateUrlParam(param, value = null) {
    this.#updateUrlParams({ [param]: value });
  }

  #updateUrlParams(updates = {}) {
    const params = new URLSearchParams(window.location.search);

    // Update all params in one go
    Object.entries(updates).forEach(([param, value]) => {
      if (value != null) {
        params.set(param, value);
      } else {
        params.delete(param);
      }
    });

    const newUrl = `${window.location.pathname}?${params.toString()}`;

    // Update URL immediately so subsequent #updateUrlParams calls read the latest state.
    // Without this, each call reads the same stale window.location.search and params don't accumulate.
    window.history.replaceState(null, '', newUrl);

    // Debounce pushState to create a history entry (enables back button) without
    // spamming history on rapid updates like slider drag.
    if (this.historyUpdateTimeout) {
      clearTimeout(this.historyUpdateTimeout);
    }
    this.historyUpdateTimeout = setTimeout(() => {
      window.history.pushState(null, '', newUrl);
      this.historyUpdateTimeout = null;
    }, 1000);
  }

  // A range input snaps its value to `step` from `min`, so the end thumb can never
  // land exactly on a file size that is not a multiple of the step. Anything within
  // one step of the end is the whole file, not a range a few hundred bytes short.
  #isFullRange(start, end) {
    const step = Number(this.endSliderTarget.step) || 1;

    return start <= 0 && end >= this.fileSizeValue - step;
  }

  // The live values of the two handles.
  #currentRange() {
    return { start: Number(this.startSliderTarget.value), end: Number(this.endSliderTarget.value) };
  }
}
