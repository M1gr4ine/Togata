import '../catalog/catalog.dart';

/// Position is explicit only for a frame jump or a manual switch. Normal
/// library activation reads the most recent progress at the time of opening.
class Ticket {
  const Ticket(
    this.film, {
    this.route,
    this.edition,
    this.bt,
    this.listing,
    this.tier,
    this.position,
    this.previousDuration,
    this.resumeCheckpoint = 0,
    this.crossSource = false,
    this.paused = false,
    this.reopened = false,
    this.fromHistory = false,
  });

  final Film film;
  final MovieSource? route;
  final BtEdition? edition;
  final BtOption? bt;
  final BtListing? listing;
  final int? tier;
  final double? position, previousDuration;
  // A retry starts at the live playhead, possibly still in the five-second lead-in.
  final double resumeCheckpoint;
  final bool crossSource;
  final bool paused, reopened, fromHistory;

  bool get torrent => bt != null || edition != null;
}
