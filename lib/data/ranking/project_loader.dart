/*
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */

import 'dart:io';
import 'dart:math';

import 'package:collection/collection.dart';
import 'package:fuzzywuzzy/fuzzywuzzy.dart' as fuzzywuzzy;
import 'package:shooting_sports_analyst/data/cache/match/match_cache.dart';
import 'package:shooting_sports_analyst/data/database/analyst_database.dart';
import 'package:shooting_sports_analyst/data/database/match/rating_project_database.dart';
import 'package:shooting_sports_analyst/data/database/schema/match.dart';
import 'package:shooting_sports_analyst/data/database/schema/ratings.dart';
import 'package:shooting_sports_analyst/data/database/schema/ratings/connectivity.dart';
import 'package:shooting_sports_analyst/data/database/schema/ratings/db_relative_score.dart';
import 'package:shooting_sports_analyst/data/database/schema/ratings/rating_report.dart';
import 'package:shooting_sports_analyst/data/ranking/connectivity/in_memory_container.dart';
import 'package:shooting_sports_analyst/data/ranking/connectivity/valid_competitors.dart';
import 'package:shooting_sports_analyst/data/ranking/deduplication/action.dart';
import 'package:shooting_sports_analyst/data/ranking/deduplication/conflict.dart';
import 'package:shooting_sports_analyst/data/ranking/deduplication/shooter_deduplicator.dart';
import 'package:shooting_sports_analyst/data/ranking/interfaces.dart';
import 'package:shooting_sports_analyst/data/ranking/member_number_correction.dart';
import 'package:shooting_sports_analyst/data/ranking/member_number_forms.dart';
import 'package:shooting_sports_analyst/data/ranking/project_settings.dart';
import 'package:shooting_sports_analyst/data/ranking/rater_types.dart';
import 'package:shooting_sports_analyst/data/ranking/timings.dart';
import 'package:shooting_sports_analyst/data/sport/builtins/links/registry.dart';
import 'package:shooting_sports_analyst/data/sport/model.dart';
import 'package:shooting_sports_analyst/logger.dart';
import 'package:shooting_sports_analyst/util.dart';

var _log = SSALogger("ProjectLoader");

sealed class RatingProjectLoadError implements ResultErr {
  String get message;
}

enum MatchLoadFailureCause {
  wrongSport,
  invalidData;

  String get message {
    return switch(this) {
      wrongSport => "Incorrect sport",
      invalidData => "Data loading failed"
    };
  }
}

class CanceledError extends RatingProjectLoadError {
  @override
  String get message => "User canceled loading";
}

class MatchLoadFailureError extends RatingProjectLoadError {
  final ResultErr underlying;
  final MatchLoadFailureCause cause;
  final DbShootingMatch? failedMatch;
  final MatchPointer? failedMatchPointer;

  MatchLoadFailureError({required this.cause, this.failedMatch, this.failedMatchPointer, required this.underlying}) {
    if(failedMatchPointer == null && failedMatch == null) {
      throw ArgumentError("At least one of failedMatch or failedMatchPointer must be provided");
    }
  }

  String get eventName {
    if(failedMatch != null) {
      return failedMatch!.eventName;
    }
    else if(failedMatchPointer != null) {
      return failedMatchPointer!.name;
    }
    else {
      return "(unknown)";
    }
  }

  @override
  String get message => "${cause.message} for $eventName (${underlying.runtimeType}: ${underlying.message})";
}

class DeduplicationError extends RatingProjectLoadError {
  String message;
  DeduplicationError(this.message);

  static Result<T, DeduplicationError> result<T>(String message) {
    return Result.err(DeduplicationError(message));
  }
}

class RatingsCalculationComplete {
  List<MatchPointer> matchesAdded;
  int get matchesAddedCount => matchesAdded.length;
  bool wasFullRecalc;
  bool wasAppend;
  bool get noCalculation => !wasFullRecalc && !wasAppend;

  RatingsCalculationComplete({required this.matchesAdded, required this.wasFullRecalc, required this.wasAppend});
}

typedef RatingProjectLoaderCallback = Future<void> Function({
  required int progress,
  required int total,
  required LoadingState state,
  String? eventName,
  String? groupName,
  int? subProgress,
  int? subTotal,
});
typedef RatingProjectLoaderDeduplicationCallback = Future<Result<List<DeduplicationAction>, DeduplicationError>> Function(RatingGroup group, List<DeduplicationCollision> deduplicationResult);

typedef RatingProjectLoaderUnableToAppendCallback = Future<bool> Function(List<MatchPointer> lastUsedMatches, List<MatchPointer> newMatches);

enum FullRecalculationReason {
  loadNotCompleted,
  ratingsSchemaChanged,
}
typedef RatingProjectLoaderFullRecalculationRequiredCallback = Future<(bool, bool)> Function(FullRecalculationReason reason);

/// RatingProjectLoaderHost contains a number of callbacks that the RatingProjectLoader
/// will call as it progresses, both to update the UI and to allow for user interaction
/// in cases where it is needed.
class RatingProjectLoaderHost {
  /// A callback for RatingProjectLoader progress. When progress and total are both 0, show no progress.
  /// When progress and total are both negative, show indeterminate progress. When total is positive,
  /// show determinate progress with progress as the counter.
  RatingProjectLoaderCallback progressCallback;

  /// A callback for when shooter deduplication is complete, and there are conflicts for the user to
  /// resolve. [deduplicationResult] is the list of detected, unresolved conflicts. The callback will be
  /// awaited by the project loader, and should return a list of actions to take to resolve the conflicts.
  ///
  /// Return Result.ok if the conflicts are resolved and/or project loading should continue. Return
  /// Result.err if project loading should stop.
  RatingProjectLoaderDeduplicationCallback deduplicationCallback;

  /// A callback called if the user requested to add new matches without a full recalculation, but they
  /// cannot be appended. The callback should return true if the project should be recalculated anyway,
  /// or false if the loader should return 'complete' without adding any matches.
  RatingProjectLoaderUnableToAppendCallback unableToAppendCallback;

  /// A callback called if this project must be fully recalculated for other reasons. See [FullRecalculationReason]
  /// for possible reasons.
  ///
  /// If recalculate is true, the project should be recalculated.
  /// If deduplicate is also true, the project should be deduplicated before recalculating. Deduplicate
  /// is ignored if recalculate is false.
  RatingProjectLoaderFullRecalculationRequiredCallback fullRecalculationRequiredCallback;

  RatingProjectLoaderHost({required this.progressCallback, required this.deduplicationCallback, required this.unableToAppendCallback, required this.fullRecalculationRequiredCallback});
}

class RatingProjectLoader {
  final DbRatingProject project;
  final RatingProjectLoaderHost host;
  final db = AnalystDatabase();
  RatingProjectSettings get settings => project.settings;
  RatingSystem get ratingSystem => settings.algorithm;
  Sport get sport => project.sport;

  bool _canceled = false;

  Timings timings = Timings();

  MemberNumberCorrectionContainer get _dataCorrections => settings.memberNumberCorrections;
  List<String> get memberNumberWhitelist => settings.memberNumberWhitelist;
  final connectivityOverlay = InMemoryConnectivityContainer();

  RatingProjectLoader(this.project, this.host, {this.parallel = false});
  DateTime wallStart = DateTime.now();

  bool parallel;
  bool inFullRecalc = false;
  bool skipDeduplication = false;

  List<String> _matchConnectivityCsv = [];
  bool dumpMatchConnectivities = false;
  Future<Result<RatingsCalculationComplete, RatingProjectLoadError>> calculateRatings({bool fullRecalc = false, bool skipDeduplication = false}) async {
    wallStart = DateTime.now();
    this.skipDeduplication = skipDeduplication;

    await MatchCache.instance.clear();
    db.invalidateProjectRatingCache(project.id);
    timings.reset();

    // Convert DB fixed-length list to editable list
    project.automaticNumberMappings = [...project.automaticNumberMappings];

    var start = DateTime.now();
    await host.progressCallback(progress: -1, total: -1, state: LoadingState.readingMatches);

    var matchPointers = project.matchesToUse();

    final sortedMatchPointers = matchPointers.sorted((a, b) => a.date!.compareTo(b.date!));

    // We want to add matches in ascending order, from oldest to newest.
    var matchesToAdd = [...sortedMatchPointers];

    // We're interested in the most recent match in addition to the full list,
    // so sort by descending date for convenience.
    var lastUsed = project.lastUsedMatches.sorted((a, b) => b.date!.compareTo(a.date!));
    bool canAppend = false;

    bool schemaChanged = !project.schemaMatches;

    // TODO: check consistency of project settings and reset if needed
    // Things to check:
    // * project sport vs match sports

    if(_canceled) {
      return Result.err(CanceledError());
    }

    // If this project records a list of matches used to calculate ratings, we
    // may be able to append to it rather than running the full calculation.
    // If every match in [matchesToAdd] is after the most recent match in [lastUsed],
    // we can append.
    if(!fullRecalc && lastUsed.isNotEmpty) {
      // a match in matchesToAdd needs to be rated if no matches in lastUsed
      // share a source and any source IDs with it
      var missingMatches = matchesToAdd.where((m) =>
        lastUsed.none((l) =>
          l.sourceCode == m.sourceCode &&
          l.sourceIds.intersects(m.sourceIds)
        )
      ).toList();
      var mostRecentMatch = lastUsed.first;
      _log.i("Checking for append: cutoff date is ${mostRecentMatch.date}");
      canAppend = project.completedFullCalculation && !fullRecalc && missingMatches.every((m) => m.date!.isAfter(mostRecentMatch.date!));
      if(canAppend) {
        matchesToAdd = missingMatches;
      }
    }
    else {
      _log.i("No last used matches (first time calculation), or full recalculation requested");
    }

    // nothing to do
    if(matchesToAdd.isEmpty && !schemaChanged) {
      _log.i("No new matches, ${lastUsed.length} last used matches");
      host.progressCallback(progress: 0, total: 0, state: LoadingState.done);
      timings.add(TimingType.wallTime, DateTime.now().difference(wallStart).inMicroseconds);
      project.loaded = DateTime.now();
      await db.saveRatingProject(project, checkName: true);
      return Result.ok(RatingsCalculationComplete(matchesAdded: [], wasFullRecalc: false, wasAppend: false));
    }

    if(!fullRecalc) {
      if(!project.completedFullCalculation) {
        Timings().add(TimingType.wallTime, DateTime.now().difference(wallStart).inMicroseconds);
        var (recalculate, deduplicate) = await host.fullRecalculationRequiredCallback(FullRecalculationReason.loadNotCompleted);
        wallStart = DateTime.now();
        if(!recalculate) {
          _log.i("User canceled calculation, returning canceled error");
          host.progressCallback(progress: 0, total: 0, state: LoadingState.done);
          return Result.err(CanceledError());
        }
        else {
          if(!deduplicate) {
            skipDeduplication = true;
          }
          fullRecalc = true;
          canAppend = false;
          matchesToAdd = sortedMatchPointers;
        }
      }
      else if(!project.schemaMatches) {
        Timings().add(TimingType.wallTime, DateTime.now().difference(wallStart).inMicroseconds);
        var (recalculate, deduplicate) = await host.fullRecalculationRequiredCallback(FullRecalculationReason.ratingsSchemaChanged);
        wallStart = DateTime.now();
        if(!recalculate) {
          _log.i("User canceled calculation, returning canceled error");
          host.progressCallback(progress: 0, total: 0, state: LoadingState.done);
          return Result.err(CanceledError());
        }
        else {
          if(!deduplicate) {
            skipDeduplication = true;
          }
          fullRecalc = true;
          canAppend = false;
          matchesToAdd = sortedMatchPointers;
        }
      }
      else if(!canAppend) {
        Timings().add(TimingType.wallTime, DateTime.now().difference(wallStart).inMicroseconds);
        var recalculate = await host.unableToAppendCallback(lastUsed, matchesToAdd);
        wallStart = DateTime.now();
        if(!recalculate) {
          _log.i("User asked to advance without calculation, returning OK");
          host.progressCallback(progress: 0, total: 0, state: LoadingState.done);
          project.loaded = DateTime.now();
          await db.saveRatingProject(project, checkName: true);
          return Result.ok(RatingsCalculationComplete(matchesAdded: [], wasFullRecalc: false, wasAppend: false));
        }
      }
    }

    if(!canAppend) {
      inFullRecalc = true;
      project.eventCount = 0;
      project.reports = [];
      project.recentReports = [];
      project.connectivityContainer.reset();
      if(fullRecalc) {
        _log.i("Unable to append: full recalculation requested");
      }
      else if(!project.completedFullCalculation) {
        _log.i("Unable to append: project has not completed a full calculation");
      }
      else {
        _log.i("Unable to append: new matches occur before the last existing match");
      }
      project.completedFullCalculation = false;
    }
    else {
      // Fixed-length list on DB load
      project.reports = [...project.reports];
      project.recentReports = [];
      _log.i("Appending ${matchesToAdd.length} matches to ratings");
      inFullRecalc = false;
    }

    project.calculating = true;
    await db.saveRatingProject(project, checkName: true, saveLinks: false);

    try {
      if(!canAppend) {
        await host.progressCallback(
          progress: 0,
          total: 1,
          state: LoadingState.clearingOldRatings,
        );
        await project.resetRatings(progressCallback: (progress, total) async {
          await host.progressCallback(
            progress: progress,
            total: total,
            state: LoadingState.clearingOldRatings,
          );
        });
      }

      var readMatchesSteps = matchesToAdd.length;
      var loadCompetitorsSteps = matchesToAdd.length * project.groups.length;
      // Main rating steps are 10 per group per match, because it's much harder than all the rest
      var mainRatingsSteps = project.groups.length * matchesToAdd.length * 10;
      var deduplicationSteps = project.groups.length;
      _totalMatchSteps = readMatchesSteps + loadCompetitorsSteps + mainRatingsSteps + deduplicationSteps;

      // If we're appending, matchesToAdd will be only the new matches.
      // If we're not appending, this will be all the matches, and
      // clearing the old list happens in the resetRatings call above.
      project.lastUsedMatches = [...project.lastUsedMatches, ...matchesToAdd];
      await db.saveRatingProject(project, checkName: true);

      if(project.sport.connectivityCalculator != null) {
        connectivityOverlay.primeConnectivityScores(project);
      }

      await host.progressCallback(
        progress: 0,
        total: _totalMatchSteps,
        state: LoadingState.readingMatches,
        subProgress: 0,
        subTotal: readMatchesSteps,
      );
      List<ShootingMatch> hydratedMatches = [];
      for(var matchPointer in matchesToAdd) {
        var dbMatch = await matchPointer.getDbMatch(db, downloadIfMissing: true, ignoreUnknownDivisions: true);
        if(dbMatch.isErr()) {
          return Result.err(MatchLoadFailureError(
            cause: MatchLoadFailureCause.invalidData,
            failedMatchPointer: matchPointer,
            underlying: dbMatch.unwrapErr(),
          ));
        }

        var matchRes = dbMatch.unwrap().hydrateSync(useCache: true);
        if(matchRes.isErr()) {
          var err = matchRes.unwrapErr();
          return Result.err(MatchLoadFailureError(
            cause: MatchLoadFailureCause.invalidData,
            failedMatchPointer: matchPointer,
            underlying: err,
          ));
        }
        else {
          var match = matchRes.unwrap();
          hydratedMatches.add(match);
          _currentMatchStep += 1;
          await host.progressCallback(
            progress: _currentMatchStep,
            total: _totalMatchSteps,
            state: LoadingState.readingMatches,
            eventName: match.name,
            subProgress: hydratedMatches.length,
            subTotal: readMatchesSteps,
          );
        }
      }

      if(Timings.enabled) timings.add(TimingType.retrieveMatches, DateTime.now().difference(start).inMicroseconds);

      host.progressCallback(progress: 0, total: matchesToAdd.length, state: LoadingState.processingScores);
      var result = await _addMatches(hydratedMatches);
      if(result.isErr()) return Result.errFrom(result);

      host.progressCallback(progress: 1, total: 1, state: LoadingState.done);
      timings.add(TimingType.wallTime, DateTime.now().difference(wallStart).inMicroseconds);

      project.completedFullCalculation = true;
      project.loaded = DateTime.now();
      project.updated = project.loaded;
      project.calculating = false;
      project.schemaVersion = project.settings.algorithm.schemaVersion;
      await db.saveRatingProject(project, checkName: true);

      if(dumpMatchConnectivities && _matchConnectivityCsv.isNotEmpty) {
        var csv = _matchConnectivityCsv.join("\n");
        var file = File("match_connectivity.csv");
        await file.writeAsString(csv);
      }
      return Result.ok(RatingsCalculationComplete(matchesAdded: matchesToAdd, wasFullRecalc: fullRecalc, wasAppend: canAppend && !fullRecalc));
    }
    finally {
      if(project.calculating) {
        project.calculating = false;
        await db.saveRatingProject(project, checkName: true, saveLinks: false);
      }
    }
  }

  void cancel() {
    _canceled = true;
  }

  // ignore: unused_element
  Future<Result<void, RatingProjectLoadError>> _addMatch(ShootingMatch match) {
    return _addMatches([match]);
  }

  Future<Result<void, RatingProjectLoadError>> _addMatchCompetitorsToGroup(RatingGroup group, List<ShootingMatch> matches, {required int startingProgress}) async {
    Map<String, bool> memberNumbersSeen = {};
    List<DbShooterRating> newRatings = [];

    var subTotal = matches.length;
    var subProgress = 0;

    for (var match in matches) {
      // update progress first so we show the correct match name
      subProgress += 1;
      _currentMatchStep += 1;
      if(subProgress % 2 == 0) {
        await host.progressCallback(
          progress: _currentMatchStep,
          total: _totalMatchSteps,
          state: LoadingState.addingCompetitors,
          eventName: match.name,
          groupName: group.name,
          subProgress: subProgress,
          subTotal: subTotal,
        );
      }

      // 1. For each match, add shooters.
      var (ratings, _) = _addShootersFromMatch(group, match);

      if(_canceled) {
        return Result.err(CanceledError());
      }

      for(var r in ratings) {
        if(memberNumbersSeen[r.memberNumber] != true) {
          newRatings.add(r);
        }
        memberNumbersSeen[r.memberNumber] = true;
      }
    }

    // 2. Deduplicate shooters.
    var dedup = sport.shooterDeduplicator;
    if(dedup != null && !skipDeduplication) {
      var start = DateTime.now();
      var dedupResult = await dedup.deduplicateShooters(
        ratingProject: project,
        group: group,
        newRatings: newRatings,
        progressCallback: (progress, total, description) async {
          var progressStep = max(5, total ~/ 250);
          if(total < 25) {
            progressStep = 1;
          }
          if(progress == 0 || progress % progressStep == 0) {
            await host.progressCallback(
              progress: _currentMatchStep,
              total: _totalMatchSteps,
              state: LoadingState.deduplicatingCompetitors,
              eventName: description,
              groupName: group.name,
              subProgress: progress,
              subTotal: total,
            );
          }
        },
      );
      if(Timings.enabled) timings.add(TimingType.dedupShooters, DateTime.now().difference(start).inMicroseconds);

      if(dedupResult.isErr()) {
        return DeduplicationError.result(dedupResult.unwrapErr().message);
      }
      else {
        bool didSomething = false;
        var conflicts = dedupResult.unwrap();
        int resolvedInSettings = 0;
        for(var conflict in conflicts) {
          if(conflict.causes.length == 1 && conflict.causes.first is FixedInSettings) {
            resolvedInSettings += 1;
            for(var action in conflict.proposedActions) {
              didSomething = true;
              _applyDeduplicationAction(group, action);
            }
          }
        }

        _log.i("Resolved $resolvedInSettings conflicts (of ${conflicts.length}) in settings");
        conflicts.removeWhere((c) => c.causes.length == 1 && c.causes.first is FixedInSettings);

        if(conflicts.length > 0) {
          Timings().add(TimingType.wallTime, DateTime.now().difference(wallStart).inMicroseconds);
          var userDedupResult = await host.deduplicationCallback(group, conflicts);
          wallStart = DateTime.now();
          if(userDedupResult.isErr()) {
            return DeduplicationError.result(userDedupResult.unwrapErr().message);
          }

          var actions = userDedupResult.unwrap();
          for(var action in actions) {
            didSomething = true;
            _applyDeduplicationAction(group, action);
          }
        }

        if(didSomething) {
          project.changedSettings();
          db.saveRatingProjectSync(project, checkName: true);
        }
      }
    }

    return Result.ok(null);
  }

  int _totalMatchSteps = 0;
  int _currentMatchStep = 0;
  Future<Result<int, RatingProjectLoadError>> _addMatchScoresToGroup(RatingGroup group, List<ShootingMatch> matches) async {
    var subTotal = matches.length;
    var subProgress = 0;

    int changeCount = 0;
    Set<DbShooterRating> changedRatings = {};

    var start = DateTime.now();
    for (var match in matches) {
      if(_canceled) {
        return Result.err(CanceledError());
      }
      final link = SportLinkRegistry().linkFor(source: match.sport, target: group.sport);

      // 3.1.1. Check recognized divisions
      var onlyDivisions = settings.recognizedDivisions[match.sourceIds.first];
      if(onlyDivisions != null) {
        List<Division> divisionsOfInterest;
        if(link != null && link.canIngest) {
          divisionsOfInterest = link.targetCompatibleFiltersFor(group.divisions).divisions.entries.where((e) => e.value).map((e) => e.key).toList();
        }
        else {
          divisionsOfInterest = group.divisions;
        }

        // Process this iff onlyDivisions contains at least one division of interest
        // e.g. this rater/dOI is prod, oD is open/limited; oD contains 0 of dOI, so
        // skip.
        //
        // e.g. this rater/dOI is lim/CO, oD is open/limited; oD contains 1 of dOI,
        // so don't skip.
        bool skip = true;
        for(var d in divisionsOfInterest) {
          if(onlyDivisions.contains(d)) {
            skip = false;
            break;
          }
        }
        if(skip) {
          continue;
        }
      }

      // 3.1.2. Rank match
      subProgress += 1;
      _currentMatchStep += 10;
      await host.progressCallback(
        progress: _currentMatchStep,
        total: _totalMatchSteps,
        state: LoadingState.processingScores,
        eventName: match.name,
        groupName: group.name,
        subProgress: subProgress,
        subTotal: subTotal,
      );
      var (newChanges, newChangeCount) = await _rankMatch(group, match);
      changeCount += newChangeCount;
      changedRatings.addAll(newChanges);
    }

    if(ratingSystem.hasAgedRatings()) {
      // 3.3. Age the ratings of all competitors in the group if necessary.
      late DateTime ageStart;
      if(Timings.enabled) ageStart = DateTime.now();
      final referenceDate = matches.last.date;
      await host.progressCallback(
        progress: _currentMatchStep,
        total: _totalMatchSteps,
        state: LoadingState.agingRatings,
        eventName: "(none)",
        groupName: group.name,
        subProgress: subProgress,
        subTotal: subTotal,
      );
      var agedRatings = await ratingSystem.ageRatings(project: project, group: group, referenceDate: referenceDate, loadedRatings: changedRatings);
      changedRatings.addAll(agedRatings);
      if(Timings.enabled) timings.add(TimingType.ageRatings, DateTime.now().difference(ageStart).inMicroseconds);
    }

    await host.progressCallback(
        progress: _currentMatchStep,
        total: _totalMatchSteps,
        state: LoadingState.persistingChanges,
        eventName: "(none)",
        groupName: group.name,
        subProgress: subProgress,
        subTotal: subTotal,
      );

    var persistStart = DateTime.now();
    await db.updateChangedRatingsSemiSync(changedRatings, group: group, project: project, onPersisted: ({required int progress, required int total, String? message}) async {
      await host.progressCallback(
        progress: _currentMatchStep,
        total: _totalMatchSteps,
        subProgress: progress,
        subTotal: total,
        state: LoadingState.persistingChanges,
        groupName: group.name,
        eventName: message,
      );
    });
    if(Timings.enabled) timings.add(TimingType.persistRatingChanges, DateTime.now().difference(persistStart).inMicroseconds);

    var count = await db.countShooterRatings(project, group);
    if(Timings.enabled) timings.add(TimingType.rateMatches, DateTime.now().difference(start).inMicroseconds);
    _log.i("Initial ratings complete for $count shooters in ${matches.length} matches in ${group.filters.activeDivisions}");

    // 3.2. DB-delete any shooters we added who recorded no scores in any matches in
    // this group.
    // TODO

    return Result.ok(changeCount);
  }

  /// Applies a deduplication action to the project.
  ///
  /// UNLIKE the pre-DB code, this function is responsible for handling any competitor
  /// merges required by the action, IN ADDITION TO updating the project settings.
  ///
  /// (Since we've already added new ratings, we need to delete any redundant ones and make
  /// sure any new ones are updated before we advance to calculating ratings.)
  void _applyDeduplicationAction(RatingGroup group, DeduplicationAction action) {
    switch(action.runtimeType) {
      // For mappings, we need to delete any source ratings, make sure the target has all relevant
      // member numbers, and copy any data we're missing to the target.
      case UserMapping || AutoMapping:
        // Update the project settings for this mapping
        var mapping = action as Mapping;
        var blacklisted = false;
        for(var sourceNumber in mapping.sourceNumbers) {
          var blacklist = settings.memberNumberMappingBlacklist[sourceNumber];
          if(blacklist?.contains(mapping.targetNumber) ?? false) {
            blacklisted = true;
            break;
          }
        }
        if(blacklisted) {
          project.addReport(RatingReport(
            type: RatingReportType.blacklistedMapping,
            severity: RatingReportSeverity.warning,
            data: BlacklistedMapping(
              sourceNumber: mapping.sourceNumbers.first,
              targetNumber: mapping.targetNumber,
              ratingGroupUuid: group.uuid,
              ratingGroupName: group.name,
              autoMapping: mapping is AutoMapping,
            ),
          ));
        }
        if(mapping is UserMapping) {
          for(var sourceNumber in mapping.sourceNumbers) {
            var duplicate = settings.addUserMapping(sourceNumber, mapping.targetNumber);
            if(duplicate) {
              project.addReport(RatingReport(
                type: RatingReportType.duplicateUserMapping,
                severity: RatingReportSeverity.warning,
                data: DuplicateUserMapping(
                  sourceNumber: sourceNumber,
                  targetNumber: mapping.targetNumber,
                  ratingGroupUuid: group.uuid,
                  ratingGroupName: group.name,
                ),
              ));
            }
          }

          // If this overrides any automatic mappings, remove them.
          project.automaticNumberMappings.removeWhere((autoMapping) => autoMapping.sourceNumbers.any((number) => mapping.sourceNumbers.contains(number)));
        }
        else {
          // If this is an auto-mapping, check to see if it supersedes other mappings,
          // and if so, create a new mapping that combines them.
          mapping as AutoMapping;
          List<DbMemberNumberMapping> otherMappings = [];
          for(var sourceNumber in mapping.sourceNumbers) {
            var existingMapping = project.lookupAutomaticNumberMapping(sourceNumber);
            if(existingMapping != null) {
              otherMappings.add(existingMapping);
            }
          }

          if(otherMappings.length == 1) {
            var existingMapping = otherMappings.first;
            if(existingMapping.targetNumber == mapping.targetNumber && existingMapping.sourceNumbers.containsOnly(mapping.sourceNumbers)) {
              project.addReport(RatingReport(
                type: RatingReportType.duplicateAutoMapping,
                severity: RatingReportSeverity.warning,
                data: DuplicateAutoMapping(
                  sourceNumbers: existingMapping.sourceNumbers.toList(),
                  targetNumber: mapping.targetNumber,
                  ratingGroupUuid: group.uuid,
                  ratingGroupName: group.name,
                ),
              ));
            }
          }

          Set<String> sourceNumbers = {};
          for(var m in otherMappings) {
            sourceNumbers.addAll(m.sourceNumbers);
          }
          sourceNumbers.addAll(mapping.sourceNumbers);

          mapping.sourceNumbers.clear();
          mapping.sourceNumbers.addAll(sourceNumbers);
          var newMapping = DbMemberNumberMapping(
            sourceNumbers: sourceNumbers.toList(),
            targetNumber: mapping.targetNumber,
          );
          var autoMappings = [...project.automaticNumberMappings];
          autoMappings.removeWhere((m) => otherMappings.contains(m));
          autoMappings.add(newMapping);
          project.automaticNumberMappings = autoMappings;
        }

        // Find any competitors who match sourceNumber and copy their data to the
        // target number.
        List<DbShooterRating> ratings = [];
        for(var sourceNumber in mapping.sourceNumbers) {
          // maybeKnownShooter here, because we might not have added all of the mapping sources yet.
          var r = db.maybeKnownShooterSync(
            project: project,
            group: group,
            memberNumber: sourceNumber,
            usePossibleMemberNumbers: true,
            useCache: true,
          );
          if(r != null) {
            ratings.add(r);
          }
        }

        // We can't necessarily use knownShooter here, because it's possible that the target number
        // was user-entered based on outside knowledge.
        var targetRating = db.maybeKnownShooterSync(
          project: project,
          group: group,
          memberNumber: mapping.targetNumber,
          usePossibleMemberNumbers: true,
          useCache: true,
        );
        // If we're in that scenario, start by checking a source rating with history, and copy the
        // mapping target number to that one.
        if(targetRating == null) {
          for(var r in ratings) {
            if(r.length > 0) {
              targetRating = r;
              break;
            }
          }
        }
        // If we still don't have a target rating, create one and copy biographical information.
        if(targetRating == null) {
          Set<String> knownMemberNumbers = {...mapping.sourceNumbers, mapping.targetNumber};
          targetRating = DbShooterRating.empty(
            sport: sport,
            memberNumber: mapping.targetNumber, // will be overwritten by copy functions
          );
          if(ratings.isNotEmpty) {
            DbShooterRating sourceRating = ratings.first;
            for(var r in ratings) {
              if(r.length > sourceRating.length) {
                sourceRating = r;
              }
              else if(r.knownMemberNumbers.length > sourceRating.knownMemberNumbers.length) {
                sourceRating = r;
              }
            }
            targetRating.copyVitalsFrom(sourceRating);
            targetRating.copyRatingFrom(sourceRating);
            targetRating.ratingGroup.value = sourceRating.ratingGroup.value;
            targetRating.project.value = project;

            targetRating.addKnownMemberNumbers(knownMemberNumbers);
            targetRating.memberNumber = mapping.targetNumber;

            if(targetRating.ratingGroup.value == null) {
              targetRating.ratingGroup.value = group;
            }
            db.upsertDbShooterRatingSync(targetRating);
          }
          else {
            // TODO: add a RatingReport for this scenario
            // I don't think it ever happens (we should always have source ratings), but
            // we can't progress without a source rating to ensure that we get the right
            // intData and doubleData on the new rating.
            _log.w("Attempted to create a target rating for ${mapping.sourceNumbers}, but no source ratings were available");
          }
        }

        if(!targetRating.ratingGroup.isLoaded) {
          targetRating.ratingGroup.loadSync();
          if(targetRating.ratingGroup.value == null) {
            targetRating.ratingGroup.value = group;
          }
        }

        // Add all of the source numbers to the target's known list
        targetRating.addKnownMemberNumbers(mapping.sourceNumbers);

        // For every source rating we can find, copy its member numbers to the target and
        // delete it.
        // If the rating has history, increment a count so we can warn the user that a full
        // recalculation will be necessary for accuracy. In the meantime, copy from the longest
        // rating to this one.
        List<DbShooterRating> ratingsWithHistory = [];
        bool eventsCopied = false;
        // see the to-do below
        // ignore: unused_local_variable
        int longestHistoryId = -1;
        int longestHistoryLength = 0;
        for(var r in ratings) {
          if(r.length > 0) {
            ratingsWithHistory.add(r);

            if(r.length > targetRating.length) {
              targetRating.copyRatingFrom(r);
              eventsCopied = true;
            }
            if(r.length > longestHistoryLength) {
              longestHistoryId = r.id;
              longestHistoryLength = r.length;
            }
          }
          // TODO: copy vitals where sensible to do so
          // based on last seen/first seen

          targetRating.addKnownMemberNumbers(r.knownMemberNumbers);

          // Don't delete the keeper. This happens on append when a mapping's target
          // number has no DbShooterRating yet (new/edited auto-mapping target, or a
          // never-seen number), but a source number already has history from a prior
          // calculation (cachedLength > 0). We promote that source to targetRating,
          // then this loop would delete it. After delete, project was still unloaded,
          // so project.value auto-loaded against the removed row and returned null at
          // upsert/cacheRating. Full recalc never promotes: ratings are new with
          // length 0, so we create an empty target instead. Append sources already
          // upserted this run usually keep links in memory and mask the bug.
          if(r.id != targetRating.id) {
            db.deleteShooterRatingSync(r);
          }
        }

        if(ratingsWithHistory.length > 1) {
          var report = RatingReport(
            type: RatingReportType.ratingMergeWithDualHistory,
            severity: RatingReportSeverity.severe,
            data: RatingMergeWithDualHistory(
              ratingIds: ratingsWithHistory.map((r) => r.id).toList(),
              memberNumbers: ratingsWithHistory.map((r) => r.memberNumber).toSet().toList(),
              ratingGroupUuid: group.uuid,
              ratingGroupName: group.name,
            ),
          );
          project.addReport(report);
        }


        db.upsertDbShooterRatingSync(targetRating, linksChanged: eventsCopied);

        break;
      case Blacklist:
        // For blacklists, we might (i.e., will; I'm in the middle of fixing it) run into cases where a
        // prior mapping and data entry fix conflict. Say A123456 enters member number L5432, and we
        // auto-map that. Then we find that the competitor's number is actually L1234, and he enters it
        // that way later. So, we'll present the user with a blacklist L5432 -> L1234. At that point,
        // if there's a rating that has both blacklisted numbers, we need to remove one.
        //
        // Only I'm not actually sure how we pick the right one, or what we show to the user.
        var blacklist = action as Blacklist;

        var existed = !settings.addBlacklistEntry(blacklist.sourceNumber, blacklist.targetNumber);
        if(existed) {
          project.addReport(RatingReport(
            type: RatingReportType.duplicateBlacklistEntry,
            severity: RatingReportSeverity.warning,
            data: DuplicateBlacklistEntry(
              sourceNumber: blacklist.sourceNumber,
              targetNumber: blacklist.targetNumber,
              ratingGroupUuid: group.uuid,
              ratingGroupName: group.name,
            ),
          ));
        }
        if(blacklist.bidirectional) {
          existed = !settings.addBlacklistEntry(blacklist.targetNumber, blacklist.sourceNumber);
          if(existed) {
            project.addReport(RatingReport(
              type: RatingReportType.duplicateBlacklistEntry,
              severity: RatingReportSeverity.warning,
              data: DuplicateBlacklistEntry(
                sourceNumber: blacklist.targetNumber,
                targetNumber: blacklist.sourceNumber,
                ratingGroupUuid: group.uuid,
                ratingGroupName: group.name,
              ),
            ));
          }
        }
        break;
      case DataEntryFix:
        // For data entry fixes, we want to delete a source rating if its name matches the deduplicator name.
        // Before we do that, though, we want to copy all of the member numbers except the source of this
        // fix from the old one, in case it has accumulated other member numbers before the first erroneous
        // data entry.
        //
        // There's code here to update mappings pointing to the source number, but I don't think we can
        // include it generally, since fixes specify a name and mappings don't—it's possible we would be
        // 'fixing' a valid mapping for a different competitor.
        // TODO: test for this case
        var fix = action as DataEntryFix;
        var existed = !settings.memberNumberCorrections.add(fix.intoCorrection());
        if(existed) {
          project.addReport(RatingReport(
            type: RatingReportType.duplicateDataEntryFix,
            severity: RatingReportSeverity.warning,
            data: DuplicateDataEntryFix(
              sourceNumber: fix.sourceNumber,
              targetNumber: fix.targetNumber,
              deduplicatorName: fix.deduplicatorName,
              ratingGroupUuid: group.uuid,
              ratingGroupName: group.name,
            ),
          ));
        }

        bool hasInternationalNumbers = false;
        var sourceRating = db.maybeKnownShooterSync(
          project: project,
          group: group,
          memberNumber: fix.sourceNumber,
          useCache: true,
        );
        if(sourceRating != null) {
          hasInternationalNumbers = sourceRating.knownMemberNumbers.any((n) {
            if(sport.shooterDeduplicator?.isInternationalNumber(n) ?? false) {
              return true;
            }

            return false;
          });
        }


        // If we enter e.g. FY115519, we also want to catch cases where the user enters A155519 or TY115519,
        // but we don't want to make a mapping that maps the same number to itself.
        var alternateForms = sport.shooterDeduplicator?.alternateForms(
          fix.sourceNumber,
          includeInternationalVariants: hasInternationalNumbers,
          includeNoncanonicalVariants: true,
        ) ?? [];
        alternateForms.removeWhere((n) => n == fix.sourceNumber);
        for(var number in alternateForms) {
          var corrections = settings.memberNumberCorrections.getByName(fix.deduplicatorName);
          bool found = false;
          for(var correction in corrections) {
            if(correction.invalidNumber == number) {
              found = true;
              break;
            }
          }
          if(!found) {
            settings.memberNumberCorrections.add(MemberNumberCorrection(
              name: fix.deduplicatorName,
              invalidNumber: number,
              correctedNumber: fix.targetNumber,
            ));
          }
        }

        if(sourceRating != null && sourceRating.deduplicatorName == fix.deduplicatorName) {
          var targetRating = db.maybeKnownShooterSync(
            project: project,
            group: group,
            memberNumber: fix.targetNumber,
            useCache: true,
          );

          // Some defensive programming advised by AI here: source and target should never be the same,
          // and fixes shouldn't have the same source and target, but just in case that's not completely
          // enforced elsewhere in the app, check against it here.
          if(targetRating != null && !identical(sourceRating, targetRating)) {
            if(sourceRating.knownMemberNumbers.any((n) => !targetRating.knownMemberNumbers.contains(n))) {
              targetRating.addKnownMemberNumbers(sourceRating.knownMemberNumbers);
              db.upsertDbShooterRatingSync(targetRating);
            }

            db.deleteShooterRatingSync(sourceRating);
          }
          else {
            sourceRating.memberNumber = fix.targetNumber;
            if(fix.sourceNumber != fix.targetNumber) {
              sourceRating.removeKnownMemberNumbers([fix.sourceNumber]);
            }
            db.upsertDbShooterRatingSync(sourceRating);
          }
        }

        // var mapping = project.lookupAutomaticNumberMapping(fix.sourceNumber);
        // if(mapping != null) {
        //   mapping.sourceNumbers = [...mapping.sourceNumbers.where((n) => n != fix.sourceNumber), fix.targetNumber];
        // }
        // mapping = project.lookupAutomaticNumberMappingByTarget(fix.sourceNumber);
        // if(mapping != null) {
        //   mapping.targetNumber = fix.targetNumber;
        // }

        // var userMapping = settings.userMemberNumberMappings[fix.sourceNumber];
        // if(userMapping != null) {
        //   settings.userMemberNumberMappings[fix.targetNumber] = userMapping;
        //   settings.userMemberNumberMappings.remove(fix.sourceNumber);
        // }
        // userMapping = settings.userMemberNumberMappings.entries.firstWhereOrNull((e) => e.value == fix.sourceNumber)?.key;
        // if(userMapping != null) {
        //   settings.userMemberNumberMappings[userMapping] = fix.targetNumber;
        // }

        break;
    }
  }

  Future<Result<void, RatingProjectLoadError>> _addMatches(List<ShootingMatch> matches) async {
    host.progressCallback(
      progress: _currentMatchStep,
      total: _totalMatchSteps,
      state: LoadingState.addingCompetitors,
    );
    int groupStep = 0;
    for(var group in project.groups) {
      _currentMatchStep += 1;

      var result = await _addMatchCompetitorsToGroup(group, matches, startingProgress: groupStep * matches.length);
      if(result.isErr()) return result;
      groupStep += 1;
    }

    List<Future<Result<int, RatingProjectLoadError>>> futures = [];
    int changeCount = 0;
    if(parallel) {
      for(var group in project.groups) {
        futures.add(_addMatchScoresToGroup(group, matches));
        // var result = await _addMatchScoresToGroup(group, matches);
        // if(result.isErr()) return result;
      }
      var results = await Future.wait(futures);
      for(var result in results) {
        if(result.isErr()) return result;
        changeCount += result.unwrap();
      }
    }
    else {
      for(var group in project.groups) {
        var result = await _addMatchScoresToGroup(group, matches);
        if(result.isErr()) return result;
        changeCount += result.unwrap();
      }
    }

    project.eventCount += changeCount;

    if(Timings.enabled) timings.matchCount += matches.length;

    // 3.3. Calculate match stats
    List<int> matchLengths = [];
    List<int> matchRoundCounts = [];
    List<int> stageRoundCounts = [];
    List<double> dqsPer100 = [];

    for(var m in matches) {
      var totalRounds = 0;
      var stages = 0;
      for(var s in m.stages) {
        if(!s.scoring.countsInRatings) continue;

        stages += 1;
        totalRounds += s.minRounds;
        stageRoundCounts.add(s.minRounds);

        if(s.minRounds <= 4) _log.d("${m.name} ${s.name} ${s.minRounds}rds");
      }
      matchLengths.add(stages);
      matchRoundCounts.add(totalRounds);

      int dqs = 0;
      for(var s in m.shooters) {
        if(s.dq) dqs += 1;
      }
      dqsPer100.add(dqs * (100 / m.shooters.length));

    }

    matchLengths.sort();
    matchRoundCounts.sort();
    stageRoundCounts.sort();
    dqsPer100.sort();

    var matchLengthMode = mode(matchLengths);
    var stageRoundsMode = mode(stageRoundCounts);
    var matchRoundsMode = mode(matchRoundCounts);

    _log.i("Match length in stages (min/max/average/median/mode): ${matchLengths.min}/${matchLengths.max}/${matchLengths.average.toStringAsFixed(1)}/${matchLengths[matchLengths.length ~/ 2]}/$matchLengthMode");
    _log.i("Match length in rounds (average/median/mode): ${matchRoundCounts.min}/${matchRoundCounts.max}/${matchRoundCounts.average.toStringAsFixed(1)}/${matchRoundCounts[matchRoundCounts.length ~/ 2]}/$matchRoundsMode");
    _log.i("Stage length in rounds (average/median/mode): ${stageRoundCounts.min}/${stageRoundCounts.max}/${stageRoundCounts.average.toStringAsFixed(1)}/${stageRoundCounts[stageRoundCounts.length ~/ 2]}/$stageRoundsMode");
    _log.i("DQs per 100 shooters (average/median): ${dqsPer100.min.toStringAsFixed(3)}/${dqsPer100.max.toStringAsFixed(3)}/${dqsPer100.average.toStringAsFixed(3)}/${dqsPer100[dqsPer100.length ~/ 2].toStringAsFixed(3)}");

    return Result.ok(null);
  }

  /// Returns the number of shooters added or updated.
  ///
  /// Use [encounter] if you want shooters to be added regardless of whether they appear
  /// in scores. (i.e., shooters who DQ on the first stage, or are no-shows but still included in the data)
  (List<DbShooterRating>, int) _addShootersFromMatch(RatingGroup group, ShootingMatch match) {
    var start = DateTime.now();
    int added = 0;
    int updated = 0;
    var shooters = _getShooters(group, match);
    // A linked match belongs to another sport. lastClassification should stay
    // the classification from the home project.
    final usesSportLink = _ingestsViaSportLink(group, match);
    List<ShooterRating> ratingsToCreate = [];
    List<DbShooterRating> ratingsToUpsert = [];
    List<DbShooterRating> newRatings = [];
    for(MatchEntry s in shooters) {

      // Process the member number:
      // First, check for a data entry fix against whatever is currently on the shooter record,
      // which may not be a valid member number at this point; if it processed to an empty number,
      // it remains on the record.
      var processed = s.memberNumber;
      var name = ShooterDeduplicator.processName(s);
      Set<String> previouslyVisitedNumbers = {processed};
      Set<String> invalidMemberNumbers = {};

      // Only one pass is needed here; after we apply a correction, we should have a valid member number
      // and can then loop below as needed.
      if(processed.isNotEmpty) {
        var corrections = _dataCorrections.getByInvalidNumber(processed);
        for(var correction in corrections) {
          if(correction.name == name) {
            processed = correction.correctedNumber;
            previouslyVisitedNumbers.add(processed);
            s.removeKnownMemberNumbers([correction.invalidNumber]);
            s.removeKnownMemberNumbers(_alternateForms(correction.invalidNumber));
            invalidMemberNumbers.add(correction.invalidNumber);
            break;
          }
        }
      }

      // First, normalize it according to the sport's rules, if we didn't find a hit on the OG data entry above.
      if(processed == s.memberNumber) {
        processed = sport.shooterDeduplicator?.processNumber(s.memberNumber) ?? ShooterDeduplicator.normalizeNumberBasic(s.memberNumber);
        previouslyVisitedNumbers.add(processed);
      }

      // Apply data corrections, checking each subsequent target for corrections where
      // it is the source, until we find no more corrections.
      bool dataEntryFixLoop = false;
      while(true) {
        // If there are data corrections for this member number, apply them.
        var corrections = _dataCorrections.getByInvalidNumber(processed);
        bool appliedCorrection = false;
        for(var correction in corrections) {
          if(correction.name == name) {
            if(processed == correction.correctedNumber) {
              // This is a no-op fix ("If johndoe enters A123456, use A123456"),
              // which we should prompt the user to remove eventually, but for now,
              // skip it.
              break;
            }
            if(previouslyVisitedNumbers.contains(correction.correctedNumber)) {
              dataEntryFixLoop = true;
              break;
            }
            invalidMemberNumbers.add(correction.invalidNumber);

            // Remove both the invalid number literally, and all of its alternate forms.
            // Alternate forms uses the sport deduplicator to generate alternate forms,
            // and does not necessarily include the original number.
            s.removeKnownMemberNumbers([correction.invalidNumber, ..._alternateForms(correction.invalidNumber)]);
            s.removeKnownMemberNumbers(_alternateForms(correction.invalidNumber));

            processed = correction.correctedNumber;
            previouslyVisitedNumbers.add(processed);
            appliedCorrection = true;
            break;
          }
        }
        if(!appliedCorrection) break;
      }

      // If the member number is empty, see if this is someone we've special-cased
      // in case they enter an empty one. (IPSC competitors in the US, mainly.)
      if(processed.isEmpty) {
        var emptyCorrection = _dataCorrections.getEmptyCorrectionByName(name);
        if(emptyCorrection != null) {
          processed = emptyCorrection.correctedNumber;
        }
      }

      // Something like "B9" is on the outside edge of plausible member numbers,
      // but there are a lot of competitors in USPSA sets with numbers like "A",
      // or "0", which we want to leave out to avoid cluttering blacklists.
      bool validCompetitor = processed.length >= sport.minimumMemberNumberLength && !s.reentry;
      if(validCompetitor) {
        // If we have a member number after processing, we can use this competitor.
        s.memberNumber = processed;

        // Look for valid mappings (user first, then auto), and apply them if found.
        // Pre-mapping forms are kept for storage on a link-ingest join/create.
        var preMappingForms = memberNumberFormsForIngest(
          number: s.memberNumber,
          projectSport: sport,
          matchSport: match.sport,
          usesSportLink: usesSportLink,
          checkUspsaAlternateForms: settings.checkUspsaAlternateForms,
        );
        var possibleNumbers = preMappingForms.lookupKeys;
        String? mappingTarget;
        bool autoMapping = false;
        for(var number in possibleNumbers) {
          mappingTarget = settings.userMemberNumberMappings[number];
          if(mappingTarget != null) {
            break;
          }

          var automaticMapping = project.lookupAutomaticNumberMapping(number);
          if(automaticMapping != null) {
            mappingTarget = automaticMapping.targetNumber;
            autoMapping = true;
            break;
          }
        }

        if(mappingTarget != null) {
          var blacklist = settings.memberNumberMappingBlacklist[s.memberNumber];
          if(blacklist?.contains(mappingTarget) ?? false) {
            project.addReport(RatingReport(
              type: RatingReportType.blacklistedMapping,
              severity: RatingReportSeverity.warning,
              data: BlacklistedMapping(
                sourceNumber: s.memberNumber,
                targetNumber: mappingTarget,
                ratingGroupUuid: group.uuid,
                ratingGroupName: group.name,
                autoMapping: autoMapping,
              ),
            ));
          }
          else {
            s.memberNumber = mappingTarget;
          }
        }

        while(true) {
        // If there are data corrections for the mapped member number, fix that
        // now.
          var corrections = _dataCorrections.getByInvalidNumber(s.memberNumber);
          bool appliedCorrection = false;
          for(var correction in corrections) {
            if(processed == correction.correctedNumber) {
              // This is a no-op fix ("If johndoe enters A123456, use A123456"),
              // which we should prompt the user to remove eventually, but for now,
              // skip it.
              break;
            }
            if(correction.name == name) {
              if(previouslyVisitedNumbers.contains(correction.correctedNumber)) {
                dataEntryFixLoop = true;
                break;
              }
              s.memberNumber = correction.correctedNumber;
              s.removeKnownMemberNumbers(_alternateForms(correction.invalidNumber));
              invalidMemberNumbers.add(correction.invalidNumber);
              previouslyVisitedNumbers.add(correction.correctedNumber);
              appliedCorrection = true;
              break;
            }
          }
          if(!appliedCorrection) break;
        }

        // If a correction applied, whatever the competitor originally typed is not a valid identity
        // for them, even if no correction named that exact string (e.g. "FOREIGN" is processed to "FR"
        // before the correction for "FR" applies). Remove it so it doesn't get copied onto the rating.
        final enteredNumber = s.originalMemberNumber;
        if(invalidMemberNumbers.isNotEmpty && enteredNumber.isNotEmpty && enteredNumber != s.memberNumber) {
          invalidMemberNumbers.add(enteredNumber);
          s.removeKnownMemberNumbers([enteredNumber]);
        }

        if(dataEntryFixLoop) {
          _log.e("Data entry fix loop detected for ${s.memberNumber}: ${previouslyVisitedNumbers.join(", ")}");
          var report = RatingReport(
            type: RatingReportType.dataEntryFixLoop,
            severity: RatingReportSeverity.severe,
            data: DataEntryFixLoop(numbers: previouslyVisitedNumbers.toList(), ratingGroupUuid: group.uuid, ratingGroupName: group.name),
          );
          project.addReport(report);
        }

        // Lookup forms follow the final (mapped/corrected) number. Storage on the
        // link path still uses the pre-mapping forms when those are the ones that
        // identified the competitor.
        final identityForms = memberNumberFormsForIngest(
          number: s.memberNumber,
          projectSport: sport,
          matchSport: match.sport,
          usesSportLink: usesSportLink,
          checkUspsaAlternateForms: settings.checkUspsaAlternateForms,
        );
        final lookupKeys = identityForms.lookupKeys;
        final formsToStore = usesSportLink
            ? preMappingForms.formsToStore
            : identityForms.formsToStore;
        final storeAlternateForms = usesSportLink
            ? preMappingForms.storeAlternateForms
            : identityForms.storeAlternateForms;

        // If doing a full recalculation, we know everyone is in the cache because we added them in previous
        // iterations of this function. In that case, we ask for 'cache only' and skip the DB query. (Time savings
        // potentially quite big?)
        final hitsInProbeOrder = <DbShooterRating>[];
        for(var lookupKey in lookupKeys) {
          var hit = db.maybeKnownShooterSync(
            project: project,
            group: group,
            memberNumber: lookupKey,
            usePossibleMemberNumbers: true,
            useCache: true,
            onlyCache: inFullRecalc,
          );
          if(hit != null) {
            hitsInProbeOrder.add(hit);
            continue;
          }
          // Ratings created earlier in this match are not cached until the loop flushes.
          final pending = ratingsToCreate.firstWhereOrNull(
            (r) => r.allPossibleMemberNumbers.contains(lookupKey) || r.memberNumber == lookupKey,
          );
          if(pending != null) {
            hitsInProbeOrder.add(pending.wrappedRating);
          }
        }
        final probe = selectProbeResult(hitsInProbeOrder);
        var rating = probe.rating;

        // A second entry in the same match that resolves to a rating we just
        // created is a duplicate; skip rather than double-counting.
        if(rating != null && ratingsToCreate.any((r) => identical(r.wrappedRating, rating))) {
          continue;
        }

        if(probe.isMultiHit) {
          project.addReport(RatingReport(
            type: RatingReportType.multipleRatingsForOneMember,
            severity: RatingReportSeverity.severe,
            data: MultipleRatingsForOneMember(
              incomingNumber: s.memberNumber,
              probedForms: lookupKeys,
              memberNumbers: probe.distinctHits.map((r) => r.memberNumber).toList(),
              ratingGroupUuid: group.uuid,
              ratingGroupName: group.name,
            ),
          ));
        }

        if(rating == null) {
          var newRating = ratingSystem.newShooterRating(s, sport: project.sport, date: match.date);
          if(usesSportLink) {
            newRating.lastClassification = project.sport.classifications.fallback();
          }
          if(storeAlternateForms) {
            newRating.allPossibleMemberNumbers.addAll(formsToStore);
          }
          ratingsToCreate.add(newRating);
          newRatings.add(newRating.wrappedRating);
          if(project.sport.connectivityCalculator != null) {
            connectivityOverlay.addNewConnectivityScore(group.uuid, 0.0);
          }
          added += 1;
        }
        else {
          rating.removeKnownMemberNumbers(invalidMemberNumbers);

          var sName = ShooterDeduplicator.processName(s);
          if(fuzzywuzzy.weightedRatio(rating.deduplicatorName, sName) < 50) {
            _log.w("$s matches $rating by member number, but names have high string difference");
            var report = RatingReport(
              type: RatingReportType.stringDifferenceNameForSameNumber,
              severity: RatingReportSeverity.info,
              data: StringDifferenceNameForSameNumber(
                names: [rating.deduplicatorName, sName],
                number: s.memberNumber,
                ratingGroupUuid: group.uuid,
                ratingGroupName: group.name,
              ),
            );
            project.addReport(report);
          }

          // Update names for existing shooters on add, to eliminate the Mel Rodero -> Mel Rodero II problem in the L2+ set
          rating.firstName = s.firstName;
          rating.lastName = s.lastName;

          if(probe.isMultiHit) {
            // Score the winner without copying the other rating's number onto it.
            // Point the match entry at the winner's primary number so later
            // literal lookups in _rankMatch still find this rating.
            s.memberNumber = rating.memberNumber;
          }
          else {
            // prefer to display newer member numbers
            rating.memberNumber = s.memberNumber;
            rating.addKnownMemberNumbers(s.knownMemberNumbers);

            // We asked for allPossibleMemberNumbers, so if this member number isn't
            // in the knownMemberNumbers list, add it.
            if(!rating.knownMemberNumbers.contains(s.memberNumber)) {
              rating.addKnownMemberNumber(s.memberNumber);
            }

            // Link path stores the full alternate set. Flag/native paths only
            // record spellings that appeared.
            if(storeAlternateForms) {
              rating.allPossibleMemberNumbers.addAll(formsToStore);
            }
          }

          if(!usesSportLink && s.classification != null) {
            if(rating.lastClassification == null || s.classification!.index < rating.lastClassification!.index) {
              rating.lastClassification = s.classification!;
            }
          }

          if(!usesSportLink) {
            rating.division = s.division;
            rating.ageCategory = s.ageCategory;
            rating.categories = [...s.categories];
          }
          if(s.female) {
            rating.female = true;
          }

          if(s.hasEmail || !rating.hasEmail) {
            rating.email = s.email;
          }

          if(s.region != null && s.region!.isNotEmpty && s.region != rating.region) {
            rating.region = s.region;
          }
          if(s.regionSubdivision != null && s.regionSubdivision!.isNotEmpty && s.regionSubdivision != rating.regionSubdivision) {
            rating.regionSubdivision = s.regionSubdivision;
          }

          if(match.date.isAfter(rating.lastSeen)) {
            rating.lastSeen = match.date;
          }
          updated += 1;

          // We don't need to wait on this yet, because a) it goes into the cache synchronously,
          // and b) if we need to get the same competitor from the DB, we will fetch it from the cache.
          ratingsToUpsert.add(rating);
        }
      }
    }

    db.writeTxnSync(() {
      for(var rating in ratingsToCreate) {
        db.newShooterRatingFromWrappedSync(rating: rating, group: group, project: project, standalone: false);
      }
      for(var rating in ratingsToUpsert) {
        db.upsertDbShooterRatingSync(rating, standalone: false);
      }
    });

    if(Timings.enabled) {
      timings.add(TimingType.addShooters, DateTime.now().difference(start).inMicroseconds);
      timings.shooterCount += added;
      timings.matchEntryCount += shooters.length;
    }

    return (newRatings, added + updated);
  }

  /// True when [match] is scored into [group] through an ingest sport link,
  /// rather than as a match in the group's own sport.
  bool _ingestsViaSportLink(RatingGroup group, ShootingMatch match) {
    final link = SportLinkRegistry().linkFor(source: match.sport, target: group.sport);
    return link != null && link.canIngest;
  }

  List<MatchEntry> _getShooters(RatingGroup group, ShootingMatch match, {bool verify = false}) {
    var filters = group.filters;
    final link = SportLinkRegistry().linkFor(source: match.sport, target: group.sport);
    if(link != null && link.canIngest) {
      filters = link.targetCompatibleFiltersFor(group.divisions);
    }
    var shooters = <MatchEntry>[];
    shooters = match.filterShooters(
      filterMode: filters.mode,
      divisions: filters.activeDivisions.toList(),
      powerFactors: [],
      classes: [],
      allowReentries: false,
    );

    var numberProcessor = ShooterDeduplicator.numberProcessor(sport);
    for(var shooter in shooters) {
      final processed = numberProcessor(shooter.memberNumber);
      if(processed.isNotEmpty) {
        // if we process to an empty number, we may have some fragment of an
        // invalid number in the field that we want to target for a data entry
        // fix, so we only commit
        shooter.memberNumber = processed;
      }
    }

    if(verify) {
      shooters.retainWhere((element) => _verifyShooter(group, element));
    }

    return shooters;
  }

  Map<Shooter, bool> _verifyCache = {};
  bool _verifyShooter(RatingGroup g, MatchEntry s) {
    if(_verifyCache.containsKey(s)) return _verifyCache[s]!;

    if(!project.settings.byStage && s.dq) {
      _verifyCache[s] = false;
      return false;
    }
    if(s.reentry) {
      _verifyCache[s] = false;
      return false;
    }

    var finalMemberNumber = s.memberNumber;
    if(s.memberNumber.isEmpty) {
      var processedName = ShooterDeduplicator.processName(s);
      var emptyCorrection = _dataCorrections.getEmptyCorrectionByName(processedName);
      if(emptyCorrection == null) {
        _verifyCache[s] = false;
        return false;
      }

      var numberProcessor = sport.shooterDeduplicator?.processNumber ?? ShooterDeduplicator.normalizeNumberBasic;
      finalMemberNumber = numberProcessor(emptyCorrection.correctedNumber);
    }

    // This is already processed, because _verifyShooter is only called from _getShooters
    // after member numbers have been processed.
    String memNum = finalMemberNumber;

    var rating = db.maybeKnownShooterSync(
      project: project,
      group: g,
      memberNumber: finalMemberNumber,
      useCache: true,
    );
    if(rating == null) {
      _verifyCache[s] = false;
      return false;
    }
    if(memberNumberWhitelist.contains(memNum)) {
      _verifyCache[s] = true;
      return true;
    }

    // if(s.memberNumber.length <= 3) {
    //   _verifyCache[s] = false;
    //   return false;
    // }

    if(s.firstName.endsWith("2") || s.lastName.endsWith("2") || s.firstName.endsWith("3") || s.firstName.endsWith("3")) {
      _verifyCache[s] = false;
      return false;
    }

    _verifyCache[s] = true;
    return true;
  }

  double get _centerStrength => sport.ratingStrengthProvider?.centerStrength ?? 1.0;

  /// Returns a set of ratings that were changed and a count of new events created.
  Future<(Set<DbShooterRating>, int)> _rankMatch(RatingGroup group, ShootingMatch match) async {
    late DateTime start;
    if(Timings.enabled) start = DateTime.now();
    var shooters = _getShooters(group, match, verify: true);
    var scores = match.getScores(shooters: shooters, scoreDQ: settings.byStage);

    // Skip when a match has no shooters in a group
    if(shooters.length == 0 && scores.length == 0) {
      return (Set<DbShooterRating>(), 0);
    }

    if(Timings.enabled) timings.add(TimingType.getShootersAndScores, DateTime.now().difference(start).inMicroseconds);

    if(Timings.enabled) start = DateTime.now();
    // Based on strength of competition, vary rating gain between 25% and 150%.
    double strengthMod = 1.0;
    final usesSportLink = _ingestsViaSportLink(group, match);
    if(sport.ratingStrengthProvider != null) {
      var matchStrength = 0.0;
      for(var shooter in shooters) {
        matchStrength += sport.ratingStrengthProvider?.strengthForClass(shooter.classification) ?? 1.0;

        // Update
        var rating = db.maybeKnownShooterSync(
          project: project,
          group: group,
          memberNumber: shooter.memberNumber,
          useCache: true,
        );
        if(rating != null) {
          if(!usesSportLink && shooter.classification != null) {
            if(rating.lastClassification == null || shooter.classification!.index < rating.lastClassification!.index) {
              rating.lastClassification = shooter.classification!;
            }
          }

          // Update the shooter's name: the most recent one is probably the most interesting/useful
          rating.firstName = shooter.firstName;
          rating.lastName = shooter.lastName;

          // Update age categories
          rating.ageCategory = shooter.ageCategory;

          // Update the shooter's member number: the CSV exports are more useful if it's the most
          // recent one. // TODO: this would be handy, but it changes the math somehow (not removing unseen?)
          // TODO: DB column for
          // rating.shooter.memberNumber = shooter.memberNumber;
        }
      }
      matchStrength = matchStrength / shooters.length;
      double levelStrengthBonus = sport.ratingStrengthProvider?.strengthBonusForMatchLevel(match.level) ?? 1.0;
      strengthMod =  (1.0 + max(-0.75, min(0.5, ((matchStrength) - _centerStrength) * 0.2))) * (levelStrengthBonus);
    }
    if(Timings.enabled) timings.add(TimingType.calcMatchStrength, DateTime.now().difference(start).inMicroseconds);

    Map<String, ShooterRating> wrappedRatings = {};
    if(Timings.enabled) start = DateTime.now();
    // Based on connectedness, vary rating gain between 80% and 120%
    double connectednessMod = 1.0;
    if(sport.connectivityCalculator != null) {
      List<double> connectivityScores = [];
      for(var shooter in shooters) {
        var rating = db.maybeKnownShooterSync(
          project: project,
          group: group,
          memberNumber: shooter.memberNumber,
          useCache: true,
        );
        if(rating != null) {
          connectivityScores.add(rating.connectivity);
          wrappedRatings[shooter.memberNumber] = ratingSystem.wrapDbRating(rating);
        }
      }

      if(connectivityScores.isNotEmpty) {
        var baseline = project.connectivityContainer.getConnectivity(group, defaultValue: sport.connectivityCalculator!.defaultBaselineConnectivity);
        var matchConnectivity = sport.connectivityCalculator!.calculateMatchConnectivity(connectivityScores);

        if(dumpMatchConnectivities) {
          _matchConnectivityCsv.add('Match,${group.name},"${match.name}",${matchConnectivity.toStringAsFixed(1)}');
        }
        connectednessMod = sport.connectivityCalculator!.getScaleFactor(connectivity: matchConnectivity, baseline: baseline);
        // _log.vv("Connectivity/baseline/mod before match: ${matchConnectivity.toStringAsFixed(1)}/${baseline.toStringAsFixed(1)}/${connectednessMod.toStringAsFixed(3)}");
      }
    }
    else {
      // We need to wrap ratings even if we don't have a connectivity calculator.
      // Done separately (rather than once, before the loop) to save a match's
      // worth of map accesses in the loop.
      for(var shooter in shooters) {
        var rating = db.maybeKnownShooterSync(
          project: project,
          group: group,
          memberNumber: shooter.memberNumber,
          useCache: true,
        );
        if(rating != null) {
          wrappedRatings[shooter.memberNumber] = ratingSystem.wrapDbRating(rating);
        }
      }
    }

    if(Timings.enabled) timings.add(TimingType.calcConnectedness, DateTime.now().difference(start).inMicroseconds);

    Map<DbShooterRating, Map<RelativeScore, RatingEvent>> changes = {};
    Set<DbShooterRating> changedRatings = {};
    int changeCount = 0;
    final officialScoreCache = <Division, ({Map<int, RelativeMatchScore> byEntryId, int competitors})>{};

    if(Timings.enabled) start = DateTime.now();
    // Process ratings for each shooter.
    if(settings.byStage) {
      Set<DbShooterRating> seenThisMatch = {};
      for(MatchStage s in match.stages) {

        var innerStart = DateTime.now();
        var (filteredShooters, filteredScores) = _filterScores(shooters, scores.values.toList(), s);

        var weightMod = 1.0 + max(-0.20, min(0.10, (s.maxPoints - 120) /  400));

        Map<ShooterRating, RelativeScore> stageScoreMap = {};
        Map<ShooterRating, RelativeMatchScore> matchScoreMap = {};

        for(var score in filteredScores) {
          String num = score.shooter.memberNumber;
          var stageScore = score.stageScores[s]!;
          var rating = wrappedRatings[num]!;
          stageScoreMap[rating] = stageScore;
          matchScoreMap[rating] = score;
        }
        if(Timings.enabled) timings.add(TimingType.scoreMap, DateTime.now().difference(innerStart).inMicroseconds);

        if(ratingSystem.mode == RatingMode.wholeEvent) {
          _processWholeEvent(
              match: match,
              group: group,
              stage: s,
              wrappedRatings: wrappedRatings,
              scores: filteredScores,
              changes: changes,
              matchStrength: strengthMod,
              connectednessMod: connectednessMod,
              weightMod: weightMod
          );
        }
        else {
          for(int i = 0; i < filteredShooters.length; i++) {
            if(ratingSystem.mode == RatingMode.roundRobin) {
              _processRoundRobin(
                match: match,
                stage: s,
                wrappedRatings: wrappedRatings,
                shooters: filteredShooters,
                scores: filteredScores,
                startIndex: i,
                changes: changes,
                matchStrength: strengthMod,
                connectednessMod: connectednessMod,
                weightMod: weightMod,
              );
            }
            else {
              _processOneshot(
                  match: match,
                  stage: s,
                  wrappedRatings: wrappedRatings,
                  shooter: filteredShooters[i],
                  scores: filteredScores,
                  stageScores: stageScoreMap,
                  matchScores: matchScoreMap,
                  changes: changes,
                  matchStrength: strengthMod,
                  connectednessMod: connectednessMod,
                  weightMod: weightMod
              );
            }
          }
        }

        changeCount += changes.length;
        _stampCanonicalScores(match, changes, officialScoreCache);
        var updateStart = DateTime.now();

        for(var r in changes.keys) {
          var changeStart = DateTime.now();

          if(!seenThisMatch.contains(r)) {
            r.lastMatchChange = 0.0;
            seenThisMatch.add(r);
          }
          double priorRating = r.rating;

          if(!r.events.isLoaded) r.events.loadSync();
          if(Timings.enabled) timings.add(TimingType.loadEvents, DateTime.now().difference(changeStart).inMicroseconds);

          changeStart = DateTime.now();
          var wrapped = ratingSystem.wrapDbRating(r);
          wrapped.updateFromEvents(changes[r]!.values.toList());
          wrapped.updateTrends(changes[r]!.values.toList());

          double updatedRating = r.rating;
          r.lastMatchChange += (updatedRating - priorRating);

          if(Timings.enabled) timings.add(TimingType.applyChanges, DateTime.now().difference(changeStart).inMicroseconds);
        }

        changedRatings.addAll(changes.keys);
        changes.clear();
        if(Timings.enabled) timings.add(TimingType.updateDbRatings, DateTime.now().difference(updateStart).inMicroseconds);
      }
    }
    else { // by match
      var allShooters = _getShooters(group, match, verify: false);
      var allScores = match.getScores(shooters: allShooters, scoreDQ: settings.byStage);
      Map<int, RelativeMatchScore> allScoresByEntryId = {
        for(var score in allScores.values) score.shooter.entryId: score,
      };

      var (filteredShooters, filteredScores) = _filterScores(shooters, scores.values.toList(), null);
      var activeEntryIds = filteredShooters.map((s) => s.entryId).toSet();

      List<RelativeMatchScore> passiveScores = [];
      for(var shooter in allShooters) {
        if(activeEntryIds.contains(shooter.entryId)) {
          continue;
        }

        var matchScore = allScoresByEntryId[shooter.entryId];
        if(matchScore == null) {
          continue;
        }

        if(_eligibleByMatchPassiveEntry(matchScore)) {
          passiveScores.add(matchScore);
        }
      }

      // wrappedRatings is built from the active/verified competitor list above; make
      // sure passive competitors are also wrapped so we can create no-op events.
      for(var score in passiveScores) {
        var memberNumber = score.shooter.memberNumber;
        if(wrappedRatings[memberNumber] != null) {
          continue;
        }

        var rating = db.maybeKnownShooterSync(
          project: project,
          group: group,
          memberNumber: memberNumber,
          useCache: true,
        );
        if(rating != null) {
          wrappedRatings[memberNumber] = ratingSystem.wrapDbRating(rating);
        }
      }

      if(filteredShooters.length < shooters.length * 0.5) {
        var dnfs = shooters.length - filteredShooters.length;
        project.addReport(RatingReport(
          type: RatingReportType.fiftyPercentDnfs,
          severity: shooters.length <= 5 ? RatingReportSeverity.info : RatingReportSeverity.warning,
          data: FiftyPercentDnfs(
            matchDbId: match.databaseId ?? -1,
            matchName: match.name,
            ratingGroupUuid: group.uuid,
            ratingGroupName: group.name,
            dnfRatio: dnfs / shooters.length,
            dnfCount: dnfs,
            competitorCount: shooters.length,
          ),
        ));
      }

      Map<ShooterRating, RelativeMatchScore> matchScoreMap = {};

      for(var score in filteredScores) {
        String num = score.shooter.memberNumber;
        matchScoreMap[wrappedRatings[num]!] = score;
      }

      if(ratingSystem.mode == RatingMode.wholeEvent) {
        _processWholeEvent(
            match: match,
            group: group,
            stage: null,
            wrappedRatings: wrappedRatings,
            scores: filteredScores,
            changes: changes,
            matchStrength: strengthMod,
            connectednessMod: connectednessMod,
            weightMod: 1.0
        );
      }
      else {
        for(int i = 0; i < filteredShooters.length; i++) {
          if(ratingSystem.mode == RatingMode.roundRobin) {
            _processRoundRobin(
              match: match,
              stage: null,
              wrappedRatings: wrappedRatings,
              shooters: filteredShooters,
              scores: filteredScores,
              startIndex: i,
              changes: changes,
              matchStrength: strengthMod,
              connectednessMod: connectednessMod,
              weightMod: 1.0,
            );
          }
          else {
            _processOneshot(
                match: match,
                stage: null,
                wrappedRatings: wrappedRatings,
                shooter: filteredShooters[i],
                scores: filteredScores,
                stageScores: matchScoreMap,
                matchScores: matchScoreMap,
                changes: changes,
                matchStrength: strengthMod,
                connectednessMod: connectednessMod,
                weightMod: 1.0
            );
          }
        }
      }

      for(var score in passiveScores) {
        String num = score.shooter.memberNumber;
        var rating = wrappedRatings[num];
        if(rating == null) {
          continue;
        }

        changes[rating.wrappedRating] ??= {};
        if(!changes[rating.wrappedRating]!.containsKey(score)) {
          var reason = score.shooter.dq ? NonRatingResultReason.dq : NonRatingResultReason.dnf;
          var noOp = ratingSystem.noOpChangeFor(
            shooter: rating,
            score: score,
            matchScore: score,
            reason: reason,
          );
          changes[rating.wrappedRating]![score] = ratingSystem.newEvent(
            rating: rating,
            match: match,
            score: score,
            matchScore: score,
            infoLines: noOp.infoLines,
            infoData: noOp.infoData,
          );
          changes[rating.wrappedRating]![score]!.apply(noOp);
        }
      }

      _stampCanonicalScores(match, changes, officialScoreCache);

      var updateStart = DateTime.now();
      changeCount += changes.length;
      for(var r in changes.keys) {
        var changeStart = DateTime.now();

        double priorRating = r.rating;
        if(!r.events.isLoaded) r.events.loadSync();
        if(Timings.enabled) timings.add(TimingType.loadEvents, DateTime.now().difference(changeStart).inMicroseconds);

        changeStart = DateTime.now();
        var wrapped = ratingSystem.wrapDbRating(r);
        wrapped.updateFromEvents(changes[r]!.values.toList());
        wrapped.updateTrends(changes[r]!.values.toList());

        double updatedRating = r.rating;
        r.lastMatchChange = updatedRating - priorRating;

        if(Timings.enabled) timings.add(TimingType.applyChanges, DateTime.now().difference(changeStart).inMicroseconds);
      }

      changedRatings.addAll(changes.keys);
      changes.clear();
      if(Timings.enabled) timings.add(TimingType.updateDbRatings, DateTime.now().difference(updateStart).inMicroseconds);
    }
    if(Timings.enabled) timings.add(TimingType.rateShooters, DateTime.now().difference(start).inMicroseconds);

    // Update connectivity
    if(Timings.enabled) start = DateTime.now();
    List<DbShooterRating> ratings = [];
    if(shooters.length > 1 && sport.connectivityCalculator != null) {
      var connectivityCompetitors = match.connectivityCompetitors(group);
      Set<DbShooterRating> shootersAtMatch = {};
      for(var c in connectivityCompetitors) {
        // Everyone who has a rating at the match will be in the cache, so we
        // can skip the DB hit.
        var rating = db.maybeKnownShooterSync(
          project: project,
          group: group,
          memberNumber: c.memberNumber,
          useCache: true,
          onlyCache: true,
        );
        if(rating != null) {
          shootersAtMatch.add(rating);
        }
      }

      var calc = sport.connectivityCalculator!;
      for(var rating in shootersAtMatch) {
        // ignoring the return value, because we always save the rating at this point
        var oldConnectivity = rating.connectivity;
        calc.updateCompetitorData(
          match: match,
          rating: rating,
          competitors: shootersAtMatch,
          competitorCount: shootersAtMatch.length,
          matchPointers: project.matchPointers,
        );
        var newConnectivity = calc.calculateRatingConnectivity(rating);

        rating.updateConnectivitySync(
          match: match,
          connectivity: newConnectivity.connectivity,
          rawConnectivity: newConnectivity.rawConnectivity,
          save: false,
        );
        connectivityOverlay.updateConnectivityScore(group.uuid, oldConnectivity, newConnectivity.connectivity);
        ratings.add(rating);
      }

      // Wait for shooter updates to finish, and batch them for speed.
      // if(ratings.isNotEmpty) {
      //   // TODO: this is necessary for connectivity calculators, at present
      //   // And it's kind of a pain in the neck to fix, because the DB connectivity
      //   // query doesn't do any filtering by competitor, which we would need here.
      //   db.upsertDbShooterRatingsSync(ratings, linksChanged: false);
      // }

      // Calculate new baseline
      List<double>? connectivityScores;
      double? connectivitySum;
      int? matchCount;
      int? competitorCount;

      if(calc.requiredBaselineData.contains(BaselineConnectivityRequiredData.connectivityScores)) {
        connectivityScores = connectivityOverlay.getConnectivityScores(group.uuid);
        competitorCount = connectivityScores.length;
      }
      if(calc.requiredBaselineData.contains(BaselineConnectivityRequiredData.connectivitySum)) {
        if(connectivityScores != null) {
          connectivitySum = connectivityScores.sum;
        }
        else {
          connectivitySum = connectivityOverlay.getConnectivitySum(group.uuid);
        }
      }
      if(calc.requiredBaselineData.contains(BaselineConnectivityRequiredData.competitorCount) && competitorCount == null) {
        competitorCount = await db.countShooterRatings(project, group);
      }
      if(calc.requiredBaselineData.contains(BaselineConnectivityRequiredData.matchCount)) {
        matchCount = project.matchPointers.length;
      }

      var baseline = calc.calculateConnectivityBaseline(
        matchCount: matchCount,
        competitorCount: competitorCount,
        connectivitySum: connectivitySum,
        connectivityScores: connectivityScores,
      );

      if(dumpMatchConnectivities) {
        _matchConnectivityCsv.add('Baseline,${group.name},"${match.name}",${baseline.toStringAsFixed(1)}');
      }
      project.connectivityContainer.add(BaselineConnectivity(
        groupUuid: group.uuid,
        connectivity: baseline,
      ));
      // _log.vv("New baseline for ${group.name} after ${match.name}: ${baseline.toStringAsFixed(1)}");
    }
    if(Timings.enabled) timings.add(TimingType.updateConnectedness, DateTime.now().difference(start).inMicroseconds);

    timings.ratingEventCount += changeCount;
    return (changedRatings, changeCount);
  }

  /// Stamp official in-division scores onto the events in [changes] wherever they
  /// differ from the score the rating system used. See [DbRatingEvent.canonicalScore].
  void _stampCanonicalScores(
    ShootingMatch match,
    Map<DbShooterRating, Map<RelativeScore, RatingEvent>> changes,
    Map<Division, ({Map<int, RelativeMatchScore> byEntryId, int competitors})> cache,
  ) {
    if(!sport.hasDivisions) return;

    for(var eventMap in changes.values) {
      for(var entry in eventMap.entries) {
        var shooter = entry.key.shooter;
        var division = shooter.division;
        if(division == null) continue;

        var official = cache[division];
        if(official == null) {
          var divisionShooters = match.filterShooters(divisions: [division]);
          var scores = match.getScores(shooters: divisionShooters);
          official = (
            byEntryId: {for(var s in scores.values) s.shooter.entryId: s},
            competitors: divisionShooters.where((s) => !s.reentry).length,
          );
          cache[division] = official;
        }

        var officialMatch = official.byEntryId[shooter.entryId];
        if(officialMatch == null) continue;

        var event = entry.value.wrappedEvent;
        RelativeScore officialEventScore = officialMatch;
        if(event.stageNumber >= 0) {
          var stageScore = officialMatch.stageScores.entries.firstWhereOrNull((e) => e.key.stageId == event.stageNumber)?.value;
          if(stageScore == null) continue;
          officialEventScore = stageScore;
        }

        var scoreDiffers = _scoresDiffer(event.score, officialEventScore);
        var matchScoreDiffers = _scoresDiffer(event.matchScore, officialMatch);
        event.canonicalScore = scoreDiffers ? DbRelativeScore.fromHydrated(officialEventScore) : null;
        event.canonicalMatchScore = matchScoreDiffers ? DbRelativeScore.fromHydrated(officialMatch) : null;
        event.canonicalCompetitors = matchScoreDiffers ? official.competitors : null;
      }
    }
  }

  bool _scoresDiffer(DbRelativeScore rated, BareRelativeScore official) {
    if(rated.place != official.place) return true;
    if((rated.ratio - official.ratio).abs() > 1e-9) return true;
    var ratedMargin = rated.ratioMargin;
    var officialMargin = official.ratioMargin;
    if((ratedMargin == null) != (officialMargin == null)) return true;
    if(ratedMargin != null && (ratedMargin - officialMargin!).abs() > 1e-9) return true;
    return false;
  }

  (List<MatchEntry>, List<RelativeMatchScore>) _filterScores(List<MatchEntry> shooters, List<RelativeMatchScore> scores, MatchStage? stage) {
    List<MatchEntry> filteredShooters = []..addAll(shooters);
    List<RelativeMatchScore> filteredScores = []..addAll(scores);
    for(var s in scores) {
      if(stage != null) {
        var stageScore = s.stageScores[stage];

        if(stageScore == null) {
          filteredScores.remove(s);
          filteredShooters.remove(s.shooter);
          // _log.w("null stage score for ${s.shooter}");
          continue;
        }

        if(!_isValid(stageScore)) {
          filteredScores.remove(s);
          filteredShooters.remove(s.shooter);
        }
      }
      else {
        if(_dnf(s)) {
          filteredScores.remove(s);
          filteredShooters.remove(s.shooter);
        }
      }
    }

    return (filteredShooters, filteredScores);
  }

  bool _isValid(RelativeStageScore score) {
    // Filter out badly marked classifier reshoots
    if(score.score.targetEventCount == 0 && score.score.rawTime <= 0.1) return false;

    // The George Williams Rule: filter out suspiciously high hit factors
    if(score.score.scoring is HitFactorScoring) {
      if(score.score.hitFactor > 30) return false;
    }

    // Filter out extremely short times that are probably DNFs or partial scores entered for DQs
    // But don't do that for PointsScoring, because fixed time is PointsScoring in USPSA and often
    // doesn't have a time entered.
    if((score.score.scoring is! PointsScoring) && score.score.rawTime <= 0.5) return false;

    // The Jalise Williams rule: filter out subminor/unknown PFs
    if(score.shooter.powerFactor.doesNotScore) return false;

    return true;
  }

  bool _dnf(RelativeMatchScore score) {
    if(score.shooter.powerFactor.doesNotScore) {
      return true;
    }

    for(var stageScore in score.stageScores.values) {
      if(!stageScore.stage.scoring.countsInRatings) {
        // skip e.g. IgnoredScoring or TimePlusChronoScoring; they can never cause a match DNF
        continue;
      }
      if(stageScore.score.rawTime <= 0.01 && stageScore.score.targetEventCount == 0 && stageScore.score.penaltyEventCount == 0) {
        return true;
      }
    }

    return false;
  }

  bool _eligibleByMatchPassiveEntry(RelativeMatchScore score) {
    return _didNotCompleteMatch(score) && _completedAtLeastOneCountedStage(score);
  }

  bool _didNotCompleteMatch(RelativeMatchScore score) {
    if(score.shooter.dq) {
      return true;
    }
    return _dnf(score);
  }

  bool _completedAtLeastOneCountedStage(RelativeMatchScore score) {
    for(var stageScore in score.stageScores.values) {
      if(!stageScore.stage.scoring.countsInRatings) {
        continue;
      }
      if(!_stageScoreLooksEmpty(stageScore)) {
        return true;
      }
    }
    return false;
  }

  bool _stageScoreLooksEmpty(RelativeStageScore stageScore) {
    return stageScore.score.rawTime <= 0.01 &&
        stageScore.score.targetEventCount == 0 &&
        stageScore.score.penaltyEventCount == 0;
  }

  Future<void> _processWholeEvent({
    required RatingGroup group,
    required ShootingMatch match,
    MatchStage? stage,
    required Map<String, ShooterRating> wrappedRatings,
    required List<RelativeMatchScore> scores,
    required Map<DbShooterRating, Map<RelativeScore, RatingEvent>> changes,
    required double matchStrength,
    required double connectednessMod,
    required double weightMod
  }) async {
    // A cache of wrapped shooter ratings, so we don't have to hit the DB every time.
    Map<String, ShooterRating> wrappedRatings = {};

    if(stage != null) {
      late DateTime start;
      if(Timings.enabled) start = DateTime.now();
      var scoreMap = <ShooterRating, RelativeScore>{};
      var matchScoreMap = <ShooterRating, RelativeMatchScore>{};
      for(var s in scores) {
        String num = s.shooter.memberNumber;

        var otherScore = s.stageScores[stage]!;
        _encounteredMemberNumber(num);

        ShooterRating rating = wrappedRatings[num]
        ?? ratingSystem.wrapDbRating(db.maybeKnownShooterSync(project: project, group: group, memberNumber: num, useCache: true)!);

        scoreMap[rating] = otherScore;
        matchScoreMap[rating] = s;
        changes[rating.wrappedRating] ??= {};
        wrappedRatings[num] = rating;
      }
      if(Timings.enabled) timings.add(TimingType.scoreMap, DateTime.now().difference(start).inMicroseconds);

      // Check for pubstomp
      if(Timings.enabled) start = DateTime.now();
      var pubstompMod = 1.0;
      if (_pubstomp(wrappedRatings, scores)) {
        pubstompMod = 0.33;
      }
      matchStrength *= pubstompMod;
      if(Timings.enabled) timings.add(TimingType.pubstomp, DateTime.now().difference(start).inMicroseconds);

      if(Timings.enabled) start = DateTime.now();
      var update = ratingSystem.updateShooterRatings(
        match: match,
        shooters: scoreMap.keys.toList(),
        scores: scoreMap,
        matchScores: matchScoreMap,
        matchStrengthMultiplier: matchStrength,
        connectednessMultiplier: connectednessMod,
        eventWeightMultiplier: weightMod,
      );
      if(Timings.enabled) timings.add(TimingType.update, DateTime.now().difference(start).inMicroseconds);

      if(Timings.enabled) start = DateTime.now();
      for(var rating in scoreMap.keys) {
        if(update[rating] == null) {
          // This can happen if the rating system declines to
          // calculate a rating change for this shooter.
          continue;
        }
        var stageScore = scoreMap[rating];
        var matchScore = matchScoreMap[rating];

        if(stageScore == null) {
          // _log.w("Null stage score for $rating on ${stage.name}");
          continue;
        }

        if(matchScore == null) {
          _log.w("Null match score for $rating on ${stage.name}");
          continue;
        }

        if(!changes[rating.wrappedRating]!.containsKey(stageScore)) {
          changes[rating.wrappedRating]![stageScore] = ratingSystem.newEvent(rating: rating, match: match, stage: stage, score: stageScore, matchScore: matchScore);
          changes[rating.wrappedRating]![stageScore]!.apply(update[rating]!);
        }
      }
      if(Timings.enabled) timings.add(TimingType.changeMap, DateTime.now().difference(start).inMicroseconds);
    }
    else { // by match
      late DateTime start;
      if(Timings.enabled) start = DateTime.now();
      var scoreMap = <ShooterRating, RelativeScore>{};
      var matchScoreMap = <ShooterRating, RelativeMatchScore>{};
      for(var s in scores) {
        String num = s.shooter.memberNumber;
        _encounteredMemberNumber(num);

        ShooterRating rating = wrappedRatings[num]
        ?? ratingSystem.wrapDbRating(db.maybeKnownShooterSync(project: project, group: group, memberNumber: num, useCache: true)!);

        scoreMap[rating] = s;
        matchScoreMap[rating] = s;
        changes[rating.wrappedRating] ??= {};
        wrappedRatings[num] = rating;
      }
      if(Timings.enabled) timings.add(TimingType.scoreMap, DateTime.now().difference(start).inMicroseconds);

      // Check for pubstomp
      if(Timings.enabled) start = DateTime.now();
      var pubstompMod = 1.0;
      if(_pubstomp(wrappedRatings, scores)) {
        pubstompMod = 0.33;
      }
      matchStrength *= pubstompMod;
      if(Timings.enabled) timings.add(TimingType.pubstomp, DateTime.now().difference(start).inMicroseconds);

      if(Timings.enabled) start = DateTime.now();
      var update = ratingSystem.updateShooterRatings(
        match: match,
        shooters: scoreMap.keys.toList(),
        scores: scoreMap,
        matchScores: matchScoreMap,
        matchStrengthMultiplier: matchStrength,
        connectednessMultiplier: connectednessMod,
      );
      if(Timings.enabled) timings.add(TimingType.update, DateTime.now().difference(start).inMicroseconds);

      if(Timings.enabled) start = DateTime.now();
      for(var rating in scoreMap.keys) {
        if(update[rating] == null) {
          // This can happen if the rating system declines to
          // calculate a rating change for this shooter.
          continue;
        }
        var score = scoreMap[rating]!;
        // You only get one rating change per match.
        if (changes[rating.wrappedRating]!.isEmpty) {
          changes[rating.wrappedRating]![score] ??= ratingSystem.newEvent(
            rating: rating,
            match: match,
            score: score,
            matchScore: score as RelativeMatchScore,
            infoLines: update[rating]!.infoLines,
            infoData: update[rating]!.infoData,
          );

          changes[rating.wrappedRating]![score]!.apply(update[rating]!);
        }
      }
      if(Timings.enabled) timings.add(TimingType.changeMap, DateTime.now().difference(start).inMicroseconds);
    }
  }

  void _processRoundRobin({
    required ShootingMatch match,
    MatchStage? stage,
    required Map<String, ShooterRating> wrappedRatings,
    required List<MatchEntry> shooters,
    required List<RelativeMatchScore> scores,
    required int startIndex,
    required Map<DbShooterRating, Map<RelativeScore, RatingEvent>> changes,
    required double matchStrength,
    required double connectednessMod,
    required double weightMod,
  }) {

    MatchEntry a = shooters[startIndex];
    var score = scores.firstWhere((element) => element.shooter == a);

    // Check for pubstomp
    var pubstompMod = 1.0;
    if(score.ratio >= 1.0) {
      if(_pubstomp(wrappedRatings, scores)) {
        pubstompMod = 0.33;
      }
    }
    matchStrength *= pubstompMod;

    for(int j = startIndex + 1; j < shooters.length; j++) {
      Shooter b = shooters[j];

      String memNumA = a.memberNumber;
      String memNumB = b.memberNumber;

      // unmarked reentries
      if(memNumA == memNumB) continue;

      ShooterRating aRating = wrappedRatings[memNumA]!;
      ShooterRating bRating = wrappedRatings[memNumB]!;

      changes[aRating.wrappedRating] ??= {};
      changes[bRating.wrappedRating] ??= {};

      RelativeMatchScore aScore = scores.firstWhere((score) => score.shooter == a);
      RelativeMatchScore bScore = scores.firstWhere((score) => score.shooter == b);

      if(stage != null) {
        RelativeScore aStageScore = aScore.stageScores[stage]!;
        RelativeScore bStageScore = bScore.stageScores[stage]!;

        _encounteredMemberNumber(memNumA);
        _encounteredMemberNumber(memNumB);

        var update = ratingSystem.updateShooterRatings(
          match: match,
          isMatchOngoing: project.matchInProgressPointers.contains(match),
          shooters: [aRating, bRating],
          scores: {
            aRating: aStageScore,
            bRating: bStageScore,
          },
          matchScores: {
            aRating: aScore,
            bRating: bScore,
          },
          matchStrengthMultiplier: matchStrength,
          connectednessMultiplier: connectednessMod,
          eventWeightMultiplier: weightMod,
        );

        changes[aRating]![aStageScore] ??=
            ratingSystem.newEvent(rating: aRating, match: match, stage: stage, score: aStageScore, matchScore: aScore);
        changes[bRating]![bStageScore] ??=
            ratingSystem.newEvent(rating: bRating, match: match, stage: stage, score: bStageScore, matchScore: bScore);

        changes[aRating]![aStageScore]!.apply(update[aRating]!);
        changes[bRating]![bStageScore]!.apply(update[bRating]!);
      }
      else {
        _encounteredMemberNumber(memNumA);
        _encounteredMemberNumber(memNumB);

        var update = ratingSystem.updateShooterRatings(
          match: match,
          isMatchOngoing: project.matchInProgressPointers.contains(match),
          shooters: [aRating, bRating],
          scores: {
            aRating: aScore,
            bRating: bScore,
          },
          matchScores: {
            aRating: aScore,
            bRating: bScore,
          },
          matchStrengthMultiplier: matchStrength,
          connectednessMultiplier: connectednessMod,
          eventWeightMultiplier: weightMod,
        );

        changes[aRating]![aScore] ??= ratingSystem.newEvent(rating: aRating, match: match, score: aScore, matchScore: aScore);
        changes[bRating]![bScore] ??= ratingSystem.newEvent(rating: bRating, match: match, score: bScore, matchScore: aScore);

        changes[aRating]![aScore.total]!.apply(update[aRating]!);
        changes[bRating]![bScore.total]!.apply(update[bRating]!);
      }
    }
  }

  void _processOneshot({
    required ShootingMatch match,
    MatchStage? stage,
    required MatchEntry shooter,
    required List<RelativeMatchScore> scores,
    required Map<String, ShooterRating> wrappedRatings,
    required Map<DbShooterRating, Map<RelativeScore, RatingEvent>> changes,
    required Map<ShooterRating, RelativeScore> stageScores,
    required Map<ShooterRating, RelativeMatchScore> matchScores,
    required double matchStrength,
    required double connectednessMod,
    required double weightMod
  }) {
    String memNum = shooter.memberNumber;

    ShooterRating rating = wrappedRatings[memNum]!;

    changes[rating.wrappedRating] ??= {};
    RelativeMatchScore score = scores.firstWhere((score) => score.shooter == shooter);

    late DateTime start;
    if(Timings.enabled) start = DateTime.now();
    // Check for pubstomp
    var pubstompMod = 1.0;
    if(score.ratio >= 1.0) {
      if(_pubstomp(wrappedRatings, scores)) {
        pubstompMod = 0.33;
      }
    }
    matchStrength *= pubstompMod;
    if(Timings.enabled) timings.add(TimingType.pubstomp, DateTime.now().difference(start).inMicroseconds);

    if(stage != null) {
      RelativeStageScore stageScore = score.stageScores[stage]!;

      // If the shooter has already had a rating change for this stage, don't recalc.
      for(var existingScore in changes[rating.wrappedRating]!.keys) {
        existingScore as RelativeStageScore;
        if(existingScore.stage == stage) return;
      }

      _encounteredMemberNumber(memNum);

      if(Timings.enabled) start = DateTime.now();
      var update = ratingSystem.updateShooterRatings(
        match: match,
        shooters: [rating],
        scores: stageScores,
        matchScores: matchScores,
        matchStrengthMultiplier: matchStrength,
        connectednessMultiplier: connectednessMod,
        eventWeightMultiplier: weightMod,
      );
      if(Timings.enabled) timings.add(TimingType.update, DateTime.now().difference(start).inMicroseconds);

      if(Timings.enabled) start = DateTime.now();
      if(!changes[rating.wrappedRating]!.containsKey(stageScore)) {
        changes[rating.wrappedRating]![stageScore] =
            ratingSystem.newEvent(rating: rating, match: match, stage: stage, score: stageScore, matchScore: score);
        var ratingChange = update[rating];
        if(ratingChange == null) {
          if(matchScores.length <= 1) {
            // solo competitors may not have updates, depending on the rater
            return;
          }
        }
        changes[rating.wrappedRating]![stageScore]!.apply(ratingChange!);
      }
      if(Timings.enabled) timings.add(TimingType.changeMap, DateTime.now().difference(start).inMicroseconds);
    }
    else {
      _encounteredMemberNumber(memNum);

      var update = ratingSystem.updateShooterRatings(
        match: match,
        shooters: [rating],
        scores: matchScores,
        matchScores: matchScores,
        matchStrengthMultiplier: matchStrength,
        connectednessMultiplier: connectednessMod,
      );

      if(update[rating] != null) {
        // You only get one rating change per match.
        if(changes[rating.wrappedRating]!.isEmpty) {
          changes[rating.wrappedRating]![score] = ratingSystem.newEvent(
            rating: rating,
            match: match,
            score: score,
            matchScore: score,
            infoLines: update[rating]!.infoLines,
            infoData: update[rating]!.infoData,
          );

          changes[rating.wrappedRating]![score]!.apply(update[rating]!);
        }
      }
    }
  }

  bool _pubstomp(Map<String, ShooterRating> wrappedRatings, List<RelativeMatchScore> scores) {
    if(sport.pubstompProvider == null) return false;

    if(scores.length < 2) return false;

    var sorted = scores.sorted((a, b) => b.ratio.compareTo(a.ratio));

    var first = sorted[0];
    var second = sorted[1];

    var firstClass = first.shooter.classification;
    var secondClass = second.shooter.classification;

    var firstRating = wrappedRatings[first.shooter.memberNumber];
    var secondRating = wrappedRatings[second.shooter.memberNumber];

    // People entered with empty or invalid member numbers
    if(firstRating == null || secondRating == null) {
      _log.w("Unexpected null in pubstomp detection");
      return false;
    }

    return sport.pubstompProvider?.isPubstomp(
      firstScore: first,
      secondScore: second,
      firstRating: firstRating,
      secondRating: secondRating,
      firstClass: firstClass,
      secondClass: secondClass,
    ) ?? false;
  }

  void _encounteredMemberNumber(String num) {
    // TODO: decide how to track this, or if we need to given DB stuff

    // _memberNumbersEncountered.add(num);
    // var mappedNum = _memberNumberMappings[num];
    // if(mappedNum != null && mappedNum != num) {
    //   _memberNumbersEncountered.add(num);
    // }
  }

  List<String> _alternateForms(String num) {
    if(sport.shooterDeduplicator != null) {
      return sport.shooterDeduplicator!.alternateForms(num);
    }
    return [num];
  }
}

enum LoadingState {
  /// Processing has not yet begun
  notStarted,
  /// In the case of a full recalculation, old ratings are being cleared
  clearingOldRatings,
  /// New matches are downloading from remote sources
  downloadingMatches,
  /// Matches are being read from the database
  readingMatches,
  /// Competitors are being added to the database
  addingCompetitors,
  /// Competitors are being deduplicated
  deduplicatingCompetitors,
  /// Scores are being processed
  processingScores,
  /// Ratings are being aged
  agingRatings,
  /// Changes are being persisted
  persistingChanges,
  /// Loading is complete
  done;

  String get label {
    switch(this) {
      case LoadingState.notStarted:
        return "not started";
      case LoadingState.clearingOldRatings:
        return "clearing old ratings";
      case LoadingState.downloadingMatches:
        return "downloading matches";
      case LoadingState.readingMatches:
        return "loading matches from database";
      case LoadingState.addingCompetitors:
        return "adding competitors";
      case LoadingState.deduplicatingCompetitors:
        return "deduplicating competitors";
      case LoadingState.processingScores:
        return "processing scores";
      case LoadingState.agingRatings:
        return "aging ratings";
      case LoadingState.persistingChanges:
        return "persisting changes";
      case LoadingState.done:
        return "finished";
    }
  }
}

extension AsyncRetainWhere<T> on List<T> {
  Future<void> retainWhereAsync(Future<bool> Function(T) test) async {
    List<T> toRemove = [];
    for(var i in this) {
      if(!(await test(i))) {
        toRemove.add(i);
      }
    }
    this.removeWhere((element) => toRemove.contains(element));
  }
}
