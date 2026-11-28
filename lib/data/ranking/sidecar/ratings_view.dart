
import 'package:shooting_sports_analyst/data/cache/ratings/rating_cache.dart';
import 'package:shooting_sports_analyst/data/database/analyst_database.dart';
import 'package:shooting_sports_analyst/data/database/schema/ratings.dart';

/// A ratings view provides read-only access into the state of a potentially-
/// calculating rating project, useful for sidecar calculators that need to
/// operate on the current ratings data even if that data has not yet been
/// fully written back to the database.
///
/// Note that 'read only' here is by convention: RatingsView returns the live
/// copies of the DB objects. Users of RatingsView must not mutate the returned
/// objects.
class RatingsDataView {
  /*
  Implementation notes:

  Ratings views exist mostly because of a dissimilarity between full recalculations
  and appends. In both cases, we defer writing to the database until we've added and
  rated all matches in a group, so pending changes remain in memory. In the full recalculation case,
  this is straightforward: everything is only in memory, so walking the cache at any
  time during the rating calculation is walking the current state of the entire project.

  In the append case, the cache is only that which has been read in the current run, and
  the ladder sidecar requires walking all ratings active in the just-ended year in
  onYearEnd. That's a union: we need to query the DB, check all of the DB results against
  the cache to see if there is a cached version, replacing the DB version in the result set
  with the cached version, and finally add any ratings from the cache to the result set
  that aren't already there.

  If, when we load from the DB, we cache anything that isn't already cached, we can use
  object equality as our equality metric from that point onward, at least for everything
  using this view. (Which is the goal.)

  TODO: may need to throw if methods in this are called from a server-mode binary with an
  isolate-local LRU cache? That invalidates all of our load assumptions, but also, all of
  our calculation is done in mono-isolate, unbounded-cache contexts.
  */
  final AnalystDatabase db = AnalystDatabase();
  final RatingCache _ratingCache = RatingCache.instance;
  final DbRatingProject project;

  RatingsDataView(this.project);

  // Future<List<DbShooterRating>> getAllRatings({
  //   required RatingGroup group, DateTime? lastSeenAfter, DateTime? lastSeenBefore, int? careerLength
  // });

  // Future<DbShooterRating> getRating({required RatingGroup group, required String memberNumber});
}