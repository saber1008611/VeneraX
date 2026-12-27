import 'dart:async';
import 'dart:collection';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// One signal for all list implementations, including wheel scrolling and
/// nested grids. Do not listen to isScrollingNotifier: a finger held still
/// can keep it true for an arbitrarily long time.
class CoverActivity extends StatefulWidget {
  const CoverActivity({super.key, required this.child});

  final Widget child;
  static final _active = <_CoverActivityState>{};
  static Completer<void>? _idle;
  static bool get moving => _active.isNotEmpty;

  static Future<void> get idle =>
      moving ? (_idle ??= Completer<void>()).future : Future<void>.value();

  @override
  State<CoverActivity> createState() => _CoverActivityState();
}

class _CoverActivityState extends State<CoverActivity> {
  static const _quiet = Duration(milliseconds: 80);
  Timer? _timer;
  bool _updated = false;

  bool _observe(ScrollNotification event) {
    if (event is ScrollUpdateNotification && event.scrollDelta != 0) {
      if (_timer == null) {
        CoverActivity._active.add(this);
        _timer = Timer(_quiet, _check);
      } else {
        _updated = true;
      }
    }
    return false;
  }

  void _check() {
    if (_updated) {
      _updated = false;
      _timer = Timer(_quiet, _check);
    } else {
      _stop();
    }
  }

  void _stop() {
    _timer?.cancel();
    _timer = null;
    if (CoverActivity._active.remove(this) && !CoverActivity.moving) {
      CoverActivity._idle?.complete();
      CoverActivity._idle = null;
    }
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      NotificationListener<ScrollNotification>(
        onNotification: _observe,
        child: widget.child,
      );
}

/// Limit starts, not cache lookups. One callback per burst for the entire
/// application. There is no ticker while idle and no per-request timer.
class CoverFrameBudget {
  final _waiting = Queue<Completer<void>>();
  int _used = 0;

  int get _limit => CoverActivity.moving ? 1 : 2;

  Future<void>? acquire() {
    if (!SchedulerBinding.instance.framesEnabled) return null;
    if (_used == 0) SchedulerBinding.instance.scheduleFrameCallback(_reset);
    if (_used < _limit) {
      _used++;
      return null;
    }
    final ready = Completer<void>();
    _waiting.addLast(ready);
    return ready.future;
  }

  void _reset(Duration _) {
    _used = 0;
    while (_used < _limit && _waiting.isNotEmpty) {
      _used++;
      _waiting.removeFirst().complete();
    }
    if (_used > 0) SchedulerBinding.instance.scheduleFrameCallback(_reset);
  }
}
