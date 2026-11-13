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
class ImageLoadQueue {
  ImageLoadQueue._();

  /// Slots available for page downloads. Enough for the pages on screen plus
  /// the one coming next; more only bursts the server.
  static int maxConcurrent = 4;

  /// A page the reader is showing, or is about to show.
  static const int page = 0;

  /// A page downloaded ahead of time (the preload window around the reader).
  static const int preload = 10;

  static int _running = 0;

  static final List<_Waiter> _waiters = [];

  /// Waits for a download slot. Always pair with [release].
  static Future<void> acquire([int priority = page]) {
    if (_running < maxConcurrent && _waiters.isEmpty) {
      _running++;
      return Future<void>.value();
    }
    final waiter = _Waiter(priority);
    // Insert behind every waiter with the same or a stronger priority, so a
    // preload never overtakes a page that is on screen.
    var index = _waiters.length;
    while (index > 0 && _waiters[index - 1].priority > priority) {
      index--;
    }
    _waiters.insert(index, waiter);
    return waiter.completer.future;
  }

  static void release() {
    if (_waiters.isNotEmpty) {
      // Hand the slot straight to the next waiter instead of freeing it, so a
      // download started right after this one cannot jump the queue.
      final waiter = _waiters.removeAt(0);
      if (!waiter.completer.isCompleted) waiter.completer.complete();
      return;
    }
    if (_running > 0) _running--;
  }

  /// Downloads waiting for a slot; for diagnostics and tests.
  static int get pending => _waiters.length;

  /// Slots in use; for diagnostics and tests.
  static int get running => _running;
}

class _Waiter {
  _Waiter(this.priority);

  final int priority;

  final completer = Completer<void>();
}
