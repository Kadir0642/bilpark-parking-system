// Tek bir ekranı, gerçek kabuktaki bağlantılarla (depo, kuyruk sonucu) ama kabuk olmadan kurar.
import 'dart:async';
import 'package:material_ui/material_ui.dart';
import 'package:bilpark/core/entry_queue.dart';
import 'package:bilpark/core/street_feed.dart';

class FeedHost extends StatefulWidget {
  final Widget Function(StreetFeed feed) builder;
  const FeedHost(this.builder, {super.key});

  @override
  State<FeedHost> createState() => FeedHostState();
}

class FeedHostState extends State<FeedHost> {
  final feed = StreetFeed(street: 'TEVFIK_BEY');
  StreamSubscription<EntrySendResult>? _sub;

  @override
  void initState() {
    super.initState();
    feed.setVisible(true);
    feed.resync();
    _sub = entryQueue.results.listen((r) => feed.checkedIn(r.body, sentAt: r.sentAt));
  }

  @override
  void dispose() {
    _sub?.cancel();
    feed.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(feed);
}
