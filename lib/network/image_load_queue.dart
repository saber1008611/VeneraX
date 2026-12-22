import 'dart:async';

/// Limits how many page images are downloaded at the same time and lets the
/// pages the reader is showing take the slots before pages fetched ahead of
/// time.
///
/// Without it every visible page and every preloaded neighbour was requested
/// at once. On a live source that burst is what the site answers first with a
/// rate limit, and on a cloud library it is what the WebDAV server queues
/// behind other requests: the page being read then arrives *after* its
/// neighbours, which is what made page 2 show up seconds after pages 1 and 3.
///
/// A slot is handed out as a [Slot] rather than a bare future because a load
/// can be abandoned while it is still queued (the reader closes, the page
/// scrolls away). A bare future could not be taken back: the abandoned waiter
/// was eventually granted a slot that nobody ever released, and after a few of
/// those every later page waited forever — the reader showed a spinner that
/// never resolved, on every source.
class ImageLoadQueue {
  ImageLoadQueue._();

  /// Slots available for page downloads. Enough for the pages on screen plus
  /// the one coming next; more only bursts the server. Measured on the tablet:
  /// four slots could not keep up with a 3 pages/s fling (1.5~2 s per image),
  /// so the visible page sat behind the whole chapter (5~15 s waits).
  static int maxConcurrent = 6;

  /// A page the reader is showing, or is about to show.
  static const int page = 0;

  /// A page downloaded ahead of time (the preload window around the reader).
  static const int preload = 10;

  /// Slots that [page] requests keep for themselves: preloads may only ever
  /// hold `maxConcurrent - pageReserved` of them.
  ///
  /// Priority alone was not enough. A fling walks the reader over dozens of
  /// pages, and the preload window queued a download around every one of them
  /// (measured: 46~62 waiting behind four slots), so the page actually on
  /// screen sat at the *back* of a queue it could never jump — 30~50 s of
  /// spinner while each download itself took about a second. Reserving slots
  /// bounds a visible page's wait to one download no matter how deep the
  /// preload queue is.
  static int pageReserved = 1;

  static int _running = 0;

  /// Slots currently held by [preload] requests.
  static int _runningPreload = 0;

  static final List<Slot> _waiters = [];

  static bool _canStart(int priority) {
    if (_running >= maxConcurrent) return false;
    if (priority > page && _runningPreload >= maxConcurrent - pageReserved) {
      return false;
    }
    return true;
  }

  static void _grant(Slot slot) {
    _running++;
    if (slot.priority > page) _runningPreload++;
    slot._granted = true;
    if (!slot.completer.isCompleted) slot.completer.complete();
  }

  /// Asks for a download slot. Always pair with [cancel] in a `finally`.
  static Slot request([int priority = page]) {
    final slot = Slot._(priority);
    if (_waiters.isEmpty && _canStart(priority)) {
      _grant(slot);
      return slot;
    }
    // Behind every waiter with a stronger priority, but ahead of the ones with
    // the same priority: the newest page request is the one the reader just
    // scrolled onto, and the older page requests in the queue are pages the
    // fling has already gone past. Serving them first is what made the page on
    // screen wait seconds behind work nobody was looking at.
    var index = 0;
    while (index < _waiters.length && _waiters[index].priority < priority) {
      index++;
    }
    _waiters.insert(index, slot);
    // A preload waiting on the reservation can leave a page slot free.
    _pump();
    return slot;
  }

  /// Upgrade in place when a speculative read comes into view.
  static void promote(Slot slot) {
    if (slot._released || slot.priority == page) return;
    slot._priority = page;
    if (slot._granted) {
      _runningPreload--;
    } else {
      _waiters.remove(slot);
      _waiters.insert(0, slot);
    }
    _pump();
  }

  /// Gives the slot back, or drops the request when it is still queued.
  ///
  /// Safe to call more than once and safe to call on a request that was never
  /// granted, which is what makes it usable from a `finally` on an abandoned
  /// load.
  static void cancel(Slot slot) {
    if (slot._released) return;
    slot._released = true;
    if (slot._granted) {
      if (_running > 0) _running--;
      if (slot.priority > page && _runningPreload > 0) _runningPreload--;
      _pump();
      return;
    }
    _waiters.remove(slot);
    if (!slot.completer.isCompleted) {
      slot.completer.completeError(const ImageLoadCancelled());
    }
  }

  /// Grants every waiter the limits currently allow, strongest priority first.
  ///
  /// A freed slot is handed to a waiting request rather than being released and
  /// re-requested, so a download started right after this one cannot jump the
  /// queue.
  static void _pump() {
    var index = 0;
    while (index < _waiters.length) {
      final waiter = _waiters[index];
      if (_canStart(waiter.priority)) {
        _waiters.removeAt(index);
        _grant(waiter);
      } else {
        index++;
      }
    }
  }

  /// Downloads waiting for a slot; for diagnostics and tests.
  static int get pending => _waiters.length;

  /// Slots in use; for diagnostics and tests.
  static int get running => _running;

  /// Slots currently held by visible-page requests.
  static int get runningPage => _running - _runningPreload;

  /// Chapter on screen (its `eid`) and the page the reader is looking at.
  ///
  /// The sliver builds rows well past the viewport; without this every row it
  /// built asked for a *page* slot, and a 12-swipe cold scroll queued 21+
  /// downloads that all outranked nothing, leaving the page actually on
  /// screen waiting 5~15 s for its turn.
  static String? _visibleChapter;

  static int _visiblePage = 0;

  /// Records where the reader is looking.
  static void noteVisible(String? chapterKey, int pageNumber) {
    _visibleChapter = chapterKey;
    _visiblePage = pageNumber;
  }

  /// Priority for the page identified by [chapterKey] and [pageNumber].
  ///
  /// Only the visible page and its immediate neighbours keep [page]; anything
  /// further away (the next chapter's rows a fling has not reached, the tail of
  /// the sliver's cache extent) becomes a [preload], so it can never delay the
  /// row somebody is reading.
  static int priorityFor(String? chapterKey, int pageNumber) {
    if (_visibleChapter == null) return page;
    if (chapterKey == null || chapterKey != _visibleChapter) return preload;
    return (pageNumber - _visiblePage).abs() <= 2 ? page : preload;
  }

  /// Slots currently held by preload requests.
  static int get runningPreload => _runningPreload;

  /// Visible-page requests waiting for a slot.
  static int get pendingPage =>
      _waiters.where((slot) => slot.priority == page).length;

  /// Preload requests waiting for a slot.
  static int get pendingPreload => _waiters.length - pendingPage;
}

/// A request for a download slot.
class Slot {
  Slot._(this._priority);

  int _priority;
  int get priority => _priority;

  final completer = Completer<void>();

  bool _granted = false;

  bool _released = false;

  /// Completes when the slot is held; throws [ImageLoadCancelled] if the
  /// request was dropped before that.
  Future<void> get ready => completer.future;
}

/// Thrown into a load that was abandoned while waiting for a slot.
class ImageLoadCancelled implements Exception {
  const ImageLoadCancelled();

  @override
  String toString() => 'ImageLoadCancelled';
}
