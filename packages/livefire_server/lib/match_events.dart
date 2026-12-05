/// Optional entry point: public match-event records
/// (`com.openfire.matchEvent`) published to consenting players' repos.
///
/// Kept out of the main barrel on purpose (review §2): repo-write
/// publishing is a per-embedder decision. The stock node wires its
/// `publishEvents.enabled` config to the OAuth repo scope request;
/// embedders instantiate [MatchEventPublisher] themselves and close it
/// on shutdown.
library;

export 'src/atproto/match_events.dart';
