import 'src/wolf_defender_engine.dart';
import 'wolf_defender.dart';
import 'wolf_defender_isolate.dart';

WolfDefender getWolfDefender(WolfDefenderBundle bundle) =>
    WolfDefenderNative(bundle);

class WolfDefenderNative implements WolfDefender {
  WolfDefenderNative(this.bundle);

  final WolfDefenderIsolateManager _manager = WolfDefenderIsolateManager();
  Future<void> _pending = Future<void>.value();

  @override
  final WolfDefenderBundle bundle;

  @override
  Future<WolfDefenderResult> classify(
    String text, {
    int windowSize = wolfDefenderDefaultWindowSize,
  }) async {
    checkWolfDefenderWindowSize(windowSize);
    return _enqueue(() async {
      await _manager.start(bundle);
      return _manager.classify(text, windowSize);
    });
  }

  /// Runs one classification at a time in the isolate.
  Future<T> _enqueue<T>(Future<T> Function() operation) {
    final result = _pending.then((_) => operation());
    _pending = result.then<void>((_) {}, onError: (_, _) {});
    return result;
  }
}
