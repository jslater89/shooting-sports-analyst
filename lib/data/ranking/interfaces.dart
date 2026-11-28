/*
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */

import 'package:collection/collection.dart';
import 'package:shooting_sports_analyst/data/database/schema/ratings.dart';
import 'package:shooting_sports_analyst/data/ranking/rater_types.dart';
import 'package:shooting_sports_analyst/data/sport/match/match.dart';
import 'package:shooting_sports_analyst/data/sport/scoring/scoring.dart';
import 'package:shooting_sports_analyst/data/sport/sport.dart';

/// A [Sport] that can provide match strength information for [Rater]'s
/// match strength mod should provide an implementation of this interface.
///
/// See uspsaSport for more. The math is tuned more or less to its values
/// (for now), so use something similar for other sports.
abstract interface class RatingStrengthProvider {
  /// Returns the strength for a given class.
  double strengthForClass(Classification? c);
  /// Returns the center strength for this sport.
  double get centerStrength;

  /// Returns a percentage multiplier for a given match level.
  double strengthBonusForMatchLevel(MatchLevel? level);
}

/// A [Sport] that can provide pubstomp information for [Rater]'s
/// pubstomp multiplier should provide an implementation of this interface.
///
/// See uspsaSport for more.
abstract interface class PubstompProvider {
  bool isPubstomp({
    required RelativeMatchScore firstScore,
    required RelativeMatchScore secondScore,
    Classification? firstClass,
    Classification? secondClass,
    required ShooterRating firstRating,
    required ShooterRating secondRating,
  });
}

/// A [Sport] that can provide default rating groups for a rating history
/// should provide an implementation of this interface.
///
/// These rating groups WILL be persisted to the database. Use a constant
/// string ID for each group in the UUID property, of the form
/// `'sportname-groupname'`.
abstract interface class RatingGroupsProvider {
  List<RatingGroup> get builtinRatingGroups;
  List<RatingGroup> get divisionRatingGroups;
  List<RatingGroup> get defaultRatingGroups;

  RatingGroup? getGroup(String uuid);
}

class DivisionRatingGroupProvider implements RatingGroupsProvider {
  final List<Division> divisions;

  DivisionRatingGroupProvider(String sportName,this.divisions, {bool includeCombined = false}) :
    divisionRatingGroups = divisions.mapIndexed((index, d) => RatingGroup(
      uuid: "${sportName.toLowerCase()}-${d.name.toLowerCase().replaceAll(" ", "-")}",
      sortOrder: index,
      sportName: sportName,
      name: d.name,
      displayName: d.shortDisplayName,
      divisionNames: [d.name],
    )).toList()
  {
    builtinRatingGroups = divisionRatingGroups;
    defaultRatingGroups = divisionRatingGroups;
    if(includeCombined) {
      var combinedGroup = RatingGroup(
        uuid: "${sportName.toLowerCase()}-combined",
        sortOrder: divisionRatingGroups.length,
        sportName: sportName,
        name: "Combined",
        displayName: "COMBINED",
        divisionNames: divisions.map((d) => d.name).toList(),
      );
      builtinRatingGroups.add(combinedGroup);
    }
  }

  @override
  final List<RatingGroup> divisionRatingGroups;

  @override
  late final List<RatingGroup> builtinRatingGroups;

  @override
  late final List<RatingGroup> defaultRatingGroups;

  @override
  RatingGroup? getGroup(String uuid) {
    return divisionRatingGroups.firstWhereOrNull((d) => d.uuid == uuid);
  }
}

abstract interface class ConnectivityCalculator {
  /// The data required for this calculator to calculate
  /// a baseline connectivity score.
  ///
  /// Only data requested in this list will be provided to
  /// [calculateConnectivityBaseline].
  List<BaselineConnectivityRequiredData> get requiredBaselineData;

  /// The data required for this calculator to calculate
  /// a competitor connectivity score.
  ///
  /// Data not requested here may be null when provided to
  /// [updateCompetitorData].
  List<CompetitorConnectivityRequiredData> get requiredCompetitorData;

  /// Calculate the baseline connectivity score for a rating
  /// group. Data requsted in [requiredBaselineData] will be
  /// provided. Other data will be null.
  double calculateConnectivityBaseline({
    int? matchCount,
    int? competitorCount,
    double? connectivitySum,
    List<double>? connectivityScores,
  });

  /// The number of matches to use for the competitor connectivity calculation.
  int get matchWindowCount;

  /// The number of matches to use for the baseline connectivity calculation.
  int get baselineMatchWindowCount;

  /// Calculate the connectivity score for a shooter.
  NewConnectivity calculateRatingConnectivity(DbShooterRating rating);

  /// Update the data structures on DbShooterRating that this calculator requires.
  ///
  /// Data not requested in [requiredCompetitorData] may be null.
  ///
  /// Return true if the project loader needs to save the rating after this call.
  /// Project loaders may batch updates, so updates made here may not be immediately
  /// persisted.
  ///
  /// [competitors] is a list of all competitors in the match.
  bool updateCompetitorData({
    required DbShooterRating rating,
    ShootingMatch? match,
    Iterable<DbShooterRating>? competitors,
    int? competitorCount,
    List<MatchPointer>? matchPointers,
  });

  /// Calculate the connectivity score for a match, given a list of
  /// connectivity scores.
  double calculateMatchConnectivity(List<double> connectivityScores);

  /// Calculate the scale factor for a given match connectivity vs. a baseline.
  ///
  /// Clamp to [minScale] and [maxScale] if they are provided.
  double getScaleFactor({
    required double connectivity,
    required double baseline,
    double minScale = 0.8,
    double maxScale = 1.2,
  });

  /// The default baseline connectivity score.
  double get defaultBaselineConnectivity;
}

/// The data required for a connectivity calculator to calculate a baseline
/// connectivity score.
enum BaselineConnectivityRequiredData {
  matchCount,
  competitorCount,
  connectivitySum,
  connectivityScores,
}

/// The data required for a connectivity calculator to calculate a competitor
/// connectivity score.
enum CompetitorConnectivityRequiredData {
  /// A simple count of competitors in the match, according to the relevant filters.
  /// This will include unrated/non-rateable competitors, but requires no database lookups.
  competitorCount,
  /// An iterable of the rating objects for each competitor in the match.
  competitorRatings,
  /// The match being added.
  match,
  /// The list of match pointers for the rating project.
  matchPointers,
}

class NewConnectivity {
  final double connectivity;
  final double rawConnectivity;

  const NewConnectivity({
    required this.connectivity,
    required this.rawConnectivity,
  });
}

/// A sidecar calculator implements support for side games and other optional features,
/// at present primarily the ladder.
abstract class ProjectSidecarCalculator {
  /// Handle calculations required when a project is fully reset.
  Future<void> onProjectReset(DbRatingProject project);

  /// Handle calculations required when a match is added to a project.
  ///
  /// This will be called immediately after the match is added to the project. New ratings
  /// may not yet be persisted to the database.
  Future<void> afterMatch({
    required DbRatingProject project,
    required RatingGroup group,
    required ShootingMatch match,
    required List<DbShooterRating> updatedRatings,
  });

  /// Handle calculations required when a year boundary is crossed.
  /// [previousMatch] and [currentMatch] are the match pointers on which the
  /// year boundary is crossed. This will be called after previousMatch has entered
  /// the rating data, but before currentMatch has.
  Future<void> onYearBoundary({
    required DbRatingProject project,
    required RatingGroup group,
    required MatchPointer previousMatch,
    required int previousYear,
    required MatchPointer currentMatch,
    required int currentYear,
  });
}
