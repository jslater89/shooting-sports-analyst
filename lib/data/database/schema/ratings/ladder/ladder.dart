import 'package:collection/collection.dart';
import 'package:isar_community/isar.dart';
import 'package:shooting_sports_analyst/data/database/schema/db_entities.dart';
import 'package:shooting_sports_analyst/data/database/schema/ratings.dart';
import 'package:shooting_sports_analyst/data/sport/builtins/uspsa.dart';

/// A rating ladder is an overlay game on top of a rating project.
///
/// A ladder sorts ratings into a set of ranks, described by [LadderRank]s.
@collection
class RatingLadder {
  Id id = Isar.autoIncrement;

  String name;
  List<LadderRank> ranks;

  List<LadderPercentiles> referencePercentiles;
  List<String> ladderGroupUuids;

  /// Organize reference percentiles (all years) by rating group.
  @ignore
  Map<String, List<LadderPercentiles>> get referencePercentilesByGroup {
    final map = <String, List<LadderPercentiles>>{};
    for (final percentiles in referencePercentiles) {
      map[percentiles.groupUuid] ??= [];
      map[percentiles.groupUuid]!.add(percentiles);
    }
    return map;
  }

  /// Organize reference percentiles (all groups) by ladder year.
  @ignore
  Map<int, List<LadderPercentiles>> get referencePercentilesByYear {
    final map = <int, List<LadderPercentiles>>{};
    for (final percentiles in referencePercentiles) {
      map[percentiles.ladderYear] ??= [];
      map[percentiles.ladderYear]!.add(percentiles);
    }
    return map;
  }

  /// Organize reference percentiles (all groups) by reference year.
  @ignore
  Map<int, List<LadderPercentiles>> get referencePercentilesByReferenceYear {
    final map = <int, List<LadderPercentiles>>{};
    for (final percentiles in referencePercentiles) {
      map[percentiles.referenceYear] ??= [];
      map[percentiles.referenceYear]!.add(percentiles);
    }
    return map;
  }

  /// The minimum number of all-time matches a shooter must have to be used in
  /// determining reference percentiles for a given year.
  int percentileCalculationEligibilityCareer = 3;
  /// The minimum number of matches in a given year that a shooter must have to be used in
  /// determining reference percentiles for that year. Nota bene: the season in question
  /// here is the season _before_ the one being ranked, since we use e.g. 2025's ratings
  /// to generate fixed, unchanging percentiles for the 2026 ladder.
  int percentileCalculationEligibilitySeason = 1;

  /// The minimum number of all-time matches a shooter must have to be eligible for a rank.
  int rankEligibilityCareer = 2;
  /// The minimum number of matches in a given year that a shooter must have to be ranked for that
  /// year. Unlike the percentile calculation eligibility, the season in question is the exactly
  /// the season being ranked; you must have at least 1 match in 2026 to be ranked for 2026, e.g.
  int rankEligibilitySeason = 1;

  /// Matches used by [LadderRankType.referenceMatchPercentage] ranks. Ranks with non-empty [referenceMatches]
  /// will override this value.
  List<MatchPointer> referenceMatches;

  /// End-of-season awards, the finalized/static ranks that are fully locked in and archived.
  final seasonAwards = IsarLinks<SeasonAward>();

  /// In-season ranks, the ongoing/dynamic ranks that may change on calculation changes.
  final seasonRanks = IsarLinks<SeasonRank>();

  RatingLadder({
    required this.name,
    required this.ranks,
    required this.ladderGroupUuids,
    this.referencePercentiles = const [],
    this.referenceMatches = const [],
    this.percentileCalculationEligibilityCareer = 3,
    this.percentileCalculationEligibilitySeason = 1,
    this.rankEligibilityCareer = 2,
    this.rankEligibilitySeason = 1,
  });

  List<LadderRank> ranksForParticipantCount(int participantCount) {
    return ranks.where((rank) =>
      rank.minimumParticipation <= participantCount
      && (rank.maximumParticipation == null || rank.maximumParticipation! >= participantCount)
    ).toList();
  }

  List<LadderRank> ranksForGroupAndYear({required RatingGroup group, required int year}) {
    final participantCount = referencePercentiles
      .firstWhereOrNull((percentiles) => percentiles.groupUuid == group.uuid && percentiles.ladderYear == year)
      ?.referenceCompetitorCount;
    return ranksForParticipantCount(participantCount ?? 0);
  }

  RatingLadder.uspsaLadder(List<MatchPointer> nationalsMatches) : this(
    name: "USPSA Ladder",
    referenceMatches: nationalsMatches,
    ranks: [
      // Ladder ranks for USPSA. Groups whose reference

      // Metal groups: Bronze/Silver/Gold. For large groups (>=300 participants), we split the metal ranks into a I and II sub-rank.
      // Small groups get a single rank.
      LadderRank(name: "Bronze I", type: LadderRankType.ratingPercentile, assignmentRule: RankAssignmentRule.shield, percentFloor: 60.0, minimumParticipation: 300),
      LadderRank(name: "Bronze II", type: LadderRankType.ratingPercentile, assignmentRule: RankAssignmentRule.shield, percentFloor: 65.0, minimumParticipation: 300),
      LadderRank(name: "Bronze", type: LadderRankType.ratingPercentile, assignmentRule: RankAssignmentRule.shield, percentFloor: 60.0, minimumParticipation: 40, maximumParticipation: 299),

      LadderRank(name: "Silver I", type: LadderRankType.ratingPercentile, assignmentRule: RankAssignmentRule.shield, percentFloor: 70.0, minimumParticipation: 300),
      LadderRank(name: "Silver II", type: LadderRankType.ratingPercentile, assignmentRule: RankAssignmentRule.shield, percentFloor: 75.0, minimumParticipation: 300),
      LadderRank(name: "Silver", type: LadderRankType.ratingPercentile, assignmentRule: RankAssignmentRule.shield, percentFloor: 70.0, minimumParticipation: 40, maximumParticipation: 299),

      LadderRank(name: "Gold I", type: LadderRankType.ratingPercentile, assignmentRule: RankAssignmentRule.shield, percentFloor: 80.0, minimumParticipation: 300),
      LadderRank(name: "Gold II", type: LadderRankType.ratingPercentile, assignmentRule: RankAssignmentRule.shield, percentFloor: 85.0, minimumParticipation: 300),
      LadderRank(name: "Gold", type: LadderRankType.ratingPercentile, assignmentRule: RankAssignmentRule.shield, percentFloor: 80.0, minimumParticipation: 40, maximumParticipation: 299),

      // Gem ranks. Large groups get get all four. Medium groups (>= 150 < 300) get Sapphire and Ruby only. Small groups (>= 40 < 150) get
      // Sapphire only.
      LadderRank(name: "Sapphire", type: LadderRankType.ratingPercentile, assignmentRule: RankAssignmentRule.shield, percentFloor: 90.0, minimumParticipation: 40),
      LadderRank(name: "Emerald", type: LadderRankType.ratingPercentile, assignmentRule: RankAssignmentRule.shield, percentFloor: 93, minimumParticipation: 300),
      LadderRank(name: "Ruby", type: LadderRankType.ratingPercentile, assignmentRule: RankAssignmentRule.shield, percentFloor: 96.0, minimumParticipation: 150),
      LadderRank(name: "Diamond", type: LadderRankType.ratingPercentile, assignmentRule: RankAssignmentRule.shield, percentFloor: 98.5, minimumParticipation: 300),

      // Challenger. Special case: must finish >= 95% at a Nationals match.
      // Challenger is valid until the end of _next_ season: you earn it at a nationals, and are considered a contender
      // until you stop finishing at or above 95%.
      LadderRank(name: "Challenger", type: LadderRankType.referenceMatchPercentage, assignmentRule: RankAssignmentRule.straightUp, duration: LadderRankDuration.nextSeason, percentFloor: 95.0, referenceMatches: []),
    ],
    ladderGroupUuids: [
      ...uspsaSport.builtinRatingGroupsProvider!.divisionRatingGroups.map((group) => group.uuid),
    ]
  );
}

/// A season award is a rank earned by a shooter in a given year.
///
/// This is the crystallized/finalized rank, assigned as part of the end-of-year
/// calculations. See SeasonRank for the ongoing/in-season rank.
@collection
class SeasonAward with DbShooterRatingEntity {
  @override
  final group = IsarLink<RatingGroup>();

  @override
  String memberNumber;

  @override
  final project = IsarLink<DbRatingProject>();

  @override
  final rating = IsarLink<DbShooterRating>();

  @Backlink(to: 'seasonAwards')
  final ladder = IsarLink<RatingLadder>();

  int year;
  LadderRank rank;

  SeasonAward({
    required this.memberNumber,
    required this.year,
    required this.rank,
    required DbRatingProject project,
    required RatingGroup group,
  }) {
    this.project.value = project;
    this.group.value = group;
  }
}

@collection
class SeasonRank with DbShooterRatingEntity {
  @Backlink(to: 'seasonRanks')
  final ladder = IsarLink<RatingLadder>();

  @override
  String memberNumber;

  @override
  final project = IsarLink<DbRatingProject>();

  @override
  final group = IsarLink<RatingGroup>();

  @override
  final rating = IsarLink<DbShooterRating>();

  int year;
  LadderRank rank;

  SeasonRank({
    required this.year,
    required this.rank,
    required this.memberNumber,
    required DbRatingProject project,
    required RatingGroup group,
    required DbShooterRating rating,
    required RatingLadder ladder,
  }) {
    this.project.value = project;
    this.group.value = group;
    this.ladder.value = ladder;
    this.rating.value = rating;
  }
}

/// Rules used to assign ranks: is there upside/downside protection, or do ranks simply get assigned
/// and removed the moment a condition is met or not met?
enum RankAssignmentRule {
  /// Ranks are assigned strictly based on the most recent percentile or percentage finish.
  straightUp,
  /// Ranks are assigned based on the peak finish in any given year.
  bestOfYear,
  /// Ranks are assigned based on the 'shield rule': you earn a rank immediately on
  /// crossing above a threshold, but you must finish below that threshold twice in a row to lose it.
  ///
  /// As a natural consequence of the above definition, if you finish (rank -1) and (rank -2) for your
  /// two most recent matches, you are only demoted to (rank -1). Only if you follow up with a finish
  /// (rank -2) again (to get to two in a row) will you be demoted to (rank -2).
  shield,
  /// Ranks are assigned based on the 'series rule': to gain or lose a rank, you must finish above or
  /// below its threshold twice in a row.
  ///
  /// The same caveat about finishes more than 1 rank up or down applies here as to the [shield] rule.
  series,
}

/// Reference percentiles for a given year. [ladderYear] is the season on which rankings are being
/// calculated, and [referenceYear] is the season used to generate the reference percentiles. (We
/// use the previous year's ratings so that the thresholds are fixed over the entirety of the ladder
/// year; that way the field getting better doesn't automatically demote you.)
@embedded
class LadderPercentiles {
  String groupUuid;
  int ladderYear;
  int get referenceYear => ladderYear - 1;

  /// The number of competitors in the reference year who are used to generate the reference percentiles.
  int referenceCompetitorCount;
  List<LadderPercentileEntry> entries;

  @ignore
  Map<double, double> get percentileMap => Map.fromEntries(entries.map((e) => MapEntry(e.percentile, e.rating)));

  LadderPercentiles({
    required this.groupUuid,
    this.ladderYear = 0,
    this.referenceCompetitorCount = 0,
    this.entries = const [],
  });
}

/// A single percentile-rating pair. p95=138.7 -> {percentile: 0.95, rating: 138.7}
@embedded
class LadderPercentileEntry {
  double percentile;
  double rating;

  LadderPercentileEntry({
    this.percentile = 0.0,
    this.rating = 0.0,
  });
}

/// A rank in a rating ladder, of one of two types.
///
/// If the rank is a [LadderRankType.ratingPercentile], the rank is based on the shooter's percentile
/// in the rating project. Percentiles are calculated from the ladder's reference percentiles.
@embedded
class LadderRank {
  String name;
  @Enumerated(EnumType.name)
  LadderRankType type;
  @Enumerated(EnumType.name)
  LadderRankDuration duration;
  @Enumerated(EnumType.name)
  RankAssignmentRule assignmentRule;

  /// The minimum percentile (for percentile-based ranks) or percentage finish (for reference-based ranks)
  /// required to earn this rank. Ranks are assigned by 'closest without going over' rule: a shooter's
  /// rank is the highest rank whose floor is less than or equal to their percentile or percentage finish.
  ///
  /// This may be modified by assignment rules; some may make ranks harder to earn or stickier, requiring
  /// multiple finishes above or below a line.
  double percentFloor;
  List<MatchPointer> referenceMatches;

  /// The minimum number of participants in the percentile calculations
  /// for this rank to be used.
  int minimumParticipation;

  /// The maximum number of participants in the percentile calculations
  /// for this rank to be used.
  int? maximumParticipation;

  LadderRank({
    this.name = "Unranked",
    this.duration = LadderRankDuration.floating,
    this.assignmentRule = RankAssignmentRule.straightUp,
    this.type = LadderRankType.ratingPercentile,
    this.percentFloor = 0.0,
    this.referenceMatches = const [],
    this.minimumParticipation = 0,
    this.maximumParticipation,
  });
}

enum LadderRankType {
  /// A rank that is based on rating percentile.
  ratingPercentile,
  /// A rank that is baed on percentage finish at any of a set of reference matches.
  referenceMatchPercentage
}

enum LadderRankDuration {
  /// A rank that is only valid for as long as its conditions are met (modulo [RankAssignmentRule]).
  floating,
  /// A rank that stays valid from the date it is earned until the end of the current season.
  season,
  /// A rank that stays valid from the date it is earned until the end of the next season.
  nextSeason,
}