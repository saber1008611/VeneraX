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
  /// the one coming next; more only bursts the server.
  static int maxConcurrent = 4;

  /// A page the reader is showing, or is about to show.
  static const int page = 0;

  /// A page downloaded ahead of time (the preload window around the reader).
  static const int preload = 10;

  static int _running = 0;

  static final List<Slot> _waiters = [];

  /// Asks for a download slot. Always pair with [cancel] in a `finally`.
  static Slot request([int priority = page]) {
    final slot = Slot._(priority);
    if (_running < maxConcurrent && _waiters.isEmpty) {
      _running++;
      slot._granted = true;
      slot.completer.complete();
      return slot;
    }
    // Insert behind every waiter with the same or a stronger priority, so a
    // preload never overtakes a page that is on screen.
    var index = _waiters.length;
    while (index > 0 && _waiters[index - 1].priority > priority) {
      index--;
    }
    _waiters.insert(index, slot);
    return slot;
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
      _handOff();
      return;
    }
    _waiters.remove(slot);
    if (!slot.completer.isCompleted) {
      slot.completer.completeError(const ImageLoadCancelled());
    }
  }

  static void _handOff() {
    if (_waiters.isNotEmpty) {
      // Hand the slot straight to the next waiter instead of freeing it, so a
      // download started right after this one cannot jump the queue.
      final waiter = _waiters.removeAt(0);
      waiter._granted = true;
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

/// A request for a download slot.
class Slot {
  Slot._(this.priority);

  final int priority;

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
