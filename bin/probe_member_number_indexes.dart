/*
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */

/// Probe the DbShooterRating member-number indexes.
///
/// Index `where()` lookups throw `DbCorrupted`, or abort the process, when a
/// secondary index points at a missing object. Filter lookups scan stored
/// objects and can still succeed.
///
///   dart run bin/probe_member_number_indexes.dart [memberNumber] [project] [group]
///
/// Defaults: FY78648, L2s Main LLR, Limited Optics.
/// Exit 0 if both member-number indexes can be walked; exit 2 if either throws.

import "dart:io";

import "package:isar_community/isar.dart";
import "package:shooting_sports_analyst/config/serialized_config.dart";
import "package:shooting_sports_analyst/data/database/analyst_database.dart";
import "package:shooting_sports_analyst/data/database/match/rating_project_database.dart";
import "package:shooting_sports_analyst/data/database/schema/ratings.dart";
import "package:shooting_sports_analyst/data/database/schema/ratings/shooter_rating.dart";
import "package:shooting_sports_analyst/flutter_native_providers.dart";
import "package:shooting_sports_analyst/logger.dart";
import "package:shooting_sports_analyst/server/providers.dart";

const String kDefaultMemberNumber = "FY78648";
const String kDefaultProjectName = "L2s Main LLR";
const String kDefaultGroupName = "Limited Optics";

final _log = SSALogger("ProbeMemberNumberIndexes");

Future<void> main(List<String> args) async {
  FlutterOrNative.debugModeProvider = ServerDebugProvider();
  FlutterOrNative.isolateModeProvider = ServerDebugProvider(isMultiIsolate: false);
  SSALogger.consoleOutput = false;
  SSALogger.fileOutput = true;
  await _log.ready;
  await ConfigLoader().readyFuture;

  final memberNumber = args.isNotEmpty ? args[0] : kDefaultMemberNumber;
  final projectName = args.length > 1 ? args[1] : kDefaultProjectName;
  final groupName = args.length > 2 ? args[2] : kDefaultGroupName;

  stdout.writeln("Opening AnalystDatabase");
  stdout.writeln("Index names: known=${AnalystDatabase.knownMemberNumbersIndex}, possible=${AnalystDatabase.allPossibleMemberNumbersIndex}");
  final db = AnalystDatabase();
  await db.ready;
  stdout.writeln("Database ready");

  var indexFailed = false;

  stdout.writeln("Counting DbShooterRating rows");
  final ratingCount = await db.isar.dbShooterRatings.count();
  stdout.writeln("DbShooterRating count: $ratingCount");

  await _probeIndex(
    label: "knownMemberNumbers filter",
    lookup: () => db.isar.dbShooterRatings.filter().dbKnownMemberNumbersElementMatches(memberNumber).findAll(),
  );
  await _probeIndex(
    label: "allPossibleMemberNumbers filter",
    lookup: () => db.isar.dbShooterRatings.filter().dbAllPossibleMemberNumbersElementMatches(memberNumber).findAll(),
  );

  stdout.writeln("Walking knownMemberNumbers where/findFirst");
  indexFailed = !(await _probeIndex(
    label: "knownMemberNumbers where",
    lookup: () async {
      final rating = await db.isar.dbShooterRatings.where().dbKnownMemberNumbersElementEqualTo(memberNumber).findFirst();
      if(rating == null) {
        return <DbShooterRating>[];
      }
      return [rating];
    },
  )) || indexFailed;

  stdout.writeln("Walking allPossibleMemberNumbers where/findFirst");
  indexFailed = !(await _probeIndex(
    label: "allPossibleMemberNumbers where",
    lookup: () async {
      final rating = await db.isar.dbShooterRatings.where().dbAllPossibleMemberNumbersElementEqualTo(memberNumber).findFirst();
      if(rating == null) {
        return <DbShooterRating>[];
      }
      return [rating];
    },
  )) || indexFailed;

  final project = await db.getRatingProjectByName(projectName);
  if(project == null) {
    stdout.writeln("Rating project not found: $projectName");
  }
  else {
    await project.dbGroups.load();
    RatingGroup? group;
    for(final candidate in project.groups) {
      if(candidate.name == groupName) {
        group = candidate;
        break;
      }
    }
    if(group == null) {
      stdout.writeln("Rating group not found: $groupName");
    }
    else {
      try {
        final rating = await db.maybeKnownShooter(
          project: project,
          group: group,
          memberNumber: memberNumber,
          usePossibleMemberNumbers: true,
        );
        if(rating == null) {
          stdout.writeln("maybeKnownShooter: miss for $memberNumber in $projectName / $groupName");
        }
        else {
          stdout.writeln("maybeKnownShooter: hit id=${rating.id} ${rating.firstName} ${rating.lastName} member=${rating.memberNumber}");
        }
      }
      catch(e, st) {
        indexFailed = true;
        stdout.writeln("maybeKnownShooter: threw $e");
        stdout.writeln(st);
      }
    }
  }

  await AnalystDatabase.close();

  if(indexFailed) {
    stdout.writeln("RESULT: member-number index lookup failed");
    exit(2);
  }
  stdout.writeln("RESULT: member-number index lookups succeeded");
}

Future<bool> _probeIndex({
  required String label,
  required Future<List<DbShooterRating>> Function() lookup,
}) async {
  try {
    final ratings = await lookup();
    stdout.writeln("$label: ${ratings.length} hit(s)");
    for(final rating in ratings.take(8)) {
      stdout.writeln("  id=${rating.id} ${rating.firstName} ${rating.lastName} member=${rating.memberNumber} known=${rating.knownMemberNumbers.join(",")} possible=${rating.allPossibleMemberNumbers.join(",")}");
    }
    return true;
  }
  catch(e, st) {
    stdout.writeln("$label: threw $e");
    stdout.writeln(st);
    return false;
  }
}
