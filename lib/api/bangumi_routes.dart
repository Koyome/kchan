import 'dart:async';

/// Start one request. Only hedge a slow or failed read, never a mutation.
Future<T> firstBangumiRead<T>(
  List<String> hosts,
  Future<T> Function(String) read,
) {
  assert(hosts.isNotEmpty);
  final result = Completer<T>();
  Timer? delay;
  int index = 0, pending = 0;
  void start() {
    if (result.isCompleted || index >= hosts.length) return;
    delay?.cancel();
    final host = hosts[index++];
    pending++;
    if (index < hosts.length) {
      delay = Timer(const Duration(milliseconds: 1800), start);
    }
    Future.sync(() => read(host)).then(
      (value) {
        if (result.isCompleted) return;
        delay?.cancel();
        result.complete(value);
      },
      onError: (Object error, StackTrace trace) {
        if (result.isCompleted) return;
        pending--;
        if (index < hosts.length) {
          start();
        } else if (pending == 0) {
          result.completeError(error, trace);
        }
      },
    );
  }

  start();
  return result.future;
}
