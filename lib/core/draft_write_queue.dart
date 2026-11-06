/// Serialize draft reads/writes across routes and repository wrappers that
/// share the same store. Completed keys are removed; one slow topic does not
/// hold up another topic or another library.
class DraftIoQueue {
  static final _stores = Expando<Map<String, Future<void>>>();

  static bool hasPending(Object store) => _stores[store]?.isNotEmpty ?? false;

  /// Normal library shutdown must wait even for actions not yet dispatched to
  /// SQLite. Each failed tail is already settled; its owner receives the error.
  static Future<void> drain(Object store) async {
    while (hasPending(store)) {
      await Future.wait<void>(List.of(_stores[store]!.values));
    }
  }

  static Future<T> run<T>(
    Object store,
    String domainKey,
    Future<T> Function() action,
  ) {
    final queues = _stores[store] ??= <String, Future<void>>{};
    final previous = queues[domainKey] ?? Future<void>.value();
    final result = previous.then<T>((_) => action());
    // Only the queue tail consumes failure. The returned original future still
    // reports it to the owning page, and the next operation can run normally.
    final tail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    queues[domainKey] = tail;
    tail.then<void>((_) {
      if (identical(queues[domainKey], tail)) queues.remove(domainKey);
    });
    return result;
  }
}
