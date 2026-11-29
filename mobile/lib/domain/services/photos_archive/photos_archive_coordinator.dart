import 'dart:async';

import 'package:logging/logging.dart';

class PhotosArchiveCoordinator {
  Future<void>? _reconcileDone;
  void Function()? _stopReconcile;
  bool _cleanupActive = false;
  bool _reconcileRequested = false;
  Future<void> Function()? _rerunReconcile;
  Future<void>? _deferredReconcile;
  final Logger _log = Logger('PhotosArchiveCoordinator');

  Future<void>? get deferredReconcile => _deferredReconcile;

  bool get isCleanupActive => _cleanupActive;

  bool get isReconcileRunning => _reconcileDone != null;

  void registerReconcile(Future<void> Function() rerun) => _rerunReconcile = rerun;

  Future<T?> runReconcile<T>(Future<T> Function() body, {required void Function() stop}) async {
    if (_cleanupActive) {
      _reconcileRequested = true;
      return null;
    }
    if (_reconcileDone != null) {
      return null;
    }
    final done = Completer<void>();
    _reconcileDone = done.future;
    _stopReconcile = stop;
    try {
      return await body();
    } finally {
      _reconcileDone = null;
      _stopReconcile = null;
      done.complete();
    }
  }

  Future<void> beginCleanup() async {
    if (_cleanupActive) {
      throw StateError('A cleanup operation is already running');
    }
    _cleanupActive = true;
    _stopReconcile?.call();
    await _reconcileDone;
  }

  Future<void> endCleanup() async {
    if (!_cleanupActive) {
      return;
    }
    _cleanupActive = false;
    final rerun = _rerunReconcile;
    if (!_reconcileRequested || rerun == null) {
      return;
    }
    _reconcileRequested = false;
    _deferredReconcile = Future.sync(rerun).catchError((Object error, StackTrace stack) {
      _log.warning('Deferred archive reconcile failed', error, stack);
    });
  }
}
