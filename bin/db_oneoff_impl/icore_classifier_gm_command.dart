/*
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */

/// ICORE matches whose division fields have at least three Grandmasters
/// at 90% or better of the division winner.
///
/// Percentage is winner time / shooter time, from cumulative time-plus
/// scoring. DQs are left unscored. A reentry keeps the better percentage
/// for that member number. The class is the class stored on the match
/// entry, and a Grandmaster who wins (100%) counts.
///
/// The 2025 IRC Limited field is the known case and is called out
/// separately. A 2025 match is treated as the IRC when its name contains
/// "IRC" or "International Revolver".
///
/// Launch: dart run bin/db_oneoffs.dart IC3

import "package:dart_console/dart_console.dart";
import "package:isar_community/isar.dart";
import "package:shooting_sports_analyst/console/labeled_progress_bar.dart";
import "package:shooting_sports_analyst/console/repl.dart";
import "package:shooting_sports_analyst/data/database/analyst_database.dart";
import "package:shooting_sports_analyst/data/database/schema/match.dart";
import "package:shooting_sports_analyst/data/sport/builtins/icore.dart";
import "package:shooting_sports_analyst/data/sport/scoring/scoring.dart";
import "package:shooting_sports_analyst/data/sport/shooter/filter_set.dart";
import "package:shooting_sports_analyst/data/sport/shooter/shooter.dart";

import "base.dart";

const double _kThreshold = 90;

class IcoreClassifierGmCommand extends DbOneoffCommand {
  IcoreClassifierGmCommand(AnalystDatabase db) : super(db);

  @override
  final String key = "IC3";

  @override
  final String title = "ICORE Classifier GMs";

  @override
  String? get description => "ICORE divisions with 3 Grandmasters at 90% or better.";

  @override
  Future<void> executor(Console console, List<MenuArgumentValue> arguments) async {
    await _icoreClassifierGms(db, console);
  }
}

class _GmFinish {
  final String name;
  final String memberNumber;
  final String classification;
  final double percentage;
  final int place;
  final bool reentry;

  _GmFinish({
    required this.name,
    required this.memberNumber,
    required this.classification,
    required this.percentage,
    required this.place,
    required this.reentry,
  });
}

class _StageHit {
  final int stageId;
  final String stageName;
  final int anyClassAt90;
  final List<_GmFinish> gmsAt90;

  _StageHit({
    required this.stageId,
    required this.stageName,
    required this.anyClassAt90,
    required this.gmsAt90,
  });
}

class _DivisionField {
  final DateTime date;
  final String matchName;
  final String divisionName;
  final String level;
  final List<String> sourceIds;
  final int entries;
  final int finishers;
  final List<_GmFinish> gmsByPercentage;
  final List<_GmFinish> finishersAt80;
  final List<_StageHit> stageHits;
  final bool irc2025;
  final bool referenceLimited;

  _DivisionField({
    required this.date,
    required this.matchName,
    required this.divisionName,
    required this.level,
    required this.sourceIds,
    required this.entries,
    required this.finishers,
    required this.gmsByPercentage,
    required this.finishersAt80,
    required this.stageHits,
    required this.irc2025,
    required this.referenceLimited,
  });

  int get over90 => gmsByPercentage.where((gm) => gm.percentage >= _kThreshold).length;
}

Future<void> _icoreClassifierGms(AnalystDatabase db, Console console) async {
  console.print("Loading ICORE matches...");
  final matches = await db.isar.dbShootingMatchs
      .where()
      .anyDate()
      .filter()
      .sportNameEqualTo(icoreSport.name)
      .sortByDate()
      .findAll();

  final bar = LabeledProgressBar(
    maxValue: matches.length,
    canHaveErrors: true,
    initialLabel: "Scoring ICORE divisions...",
  );

  final histogram = <int, int>{0: 0, 1: 0, 2: 0, 3: 0};
  var hydrateErrors = 0;
  var classifierDumps = 0;
  var divisionFields = 0;
  final kept = <_DivisionField>[];

  for (final dbMatch in matches) {
    bar.tick(dbMatch.eventName);
    if (_isClassifierDump(dbMatch)) {
      classifierDumps += 1;
      continue;
    }
    final fieldResults = await _scoreMatch(dbMatch);
    if (fieldResults == null) {
      bar.error("Hydrate failed: ${dbMatch.eventName}");
      hydrateErrors += 1;
      continue;
    }

    for (final field in fieldResults) {
      divisionFields += 1;
      final bucket = field.over90 >= 3 ? 3 : field.over90;
      histogram[bucket] = (histogram[bucket] ?? 0) + 1;
      if (field.over90 >= 2 || field.irc2025 || field.stageHits.isNotEmpty) {
        kept.add(field);
      }
    }
  }
  bar.complete();

  kept.sort((a, b) {
    final byDate = a.date.compareTo(b.date);
    if (byDate != 0) {
      return byDate;
    }
    final byName = a.matchName.compareTo(b.matchName);
    if (byName != 0) {
      return byName;
    }
    return a.divisionName.compareTo(b.divisionName);
  });

  final qualifying = kept.where((field) => field.over90 >= 3).toList();
  final reference = qualifying.where((field) => field.referenceLimited).toList();
  final outside = qualifying.where((field) => !field.referenceLimited).toList();
  final near = kept.where((field) => field.over90 == 2).toList();
  final irc = kept.where((field) => field.irc2025).toList();
  final stageOutside = kept.where((field) => field.stageHits.isNotEmpty && !field.referenceLimited).toList();
  final stageReference = kept.where((field) => field.stageHits.isNotEmpty && field.referenceLimited).toList();

  final buf = StringBuffer();
  buf.writeln("ICORE classifier check: 3 or more Grandmasters at >= 90% of the division winner.");
  buf.writeln("Percentage is winner time / shooter time. DQs are unscored. Reentries keep the better percentage, by member number.");
  buf.writeln("Grandmaster is the class stored on the match entry. A Grandmaster winner counts.");
  buf.writeln("Matches scanned: ${matches.length}. Classifier-dump pseudo-matches skipped: $classifierDumps. Hydrate failures: $hydrateErrors. Division fields scored: $divisionFields.");
  buf.writeln("Division fields by Grandmasters at >= 90%: "
      "0=${histogram[0]}, 1=${histogram[1]}, 2=${histogram[2]}, 3+=${histogram[3]}.");
  buf.writeln("Qualifying division fields: ${qualifying.length}.");
  buf.writeln("2025 IRC Limited: ${reference.length}.");
  buf.writeln("Outside 2025 IRC Limited: ${outside.length}.");
  buf.writeln("Stages with 3 or more Grandmasters at >= 90% of the stage winner, outside 2025 IRC Limited: "
      "${stageOutside.fold<int>(0, (sum, field) => sum + field.stageHits.length)} "
      "across ${stageOutside.length} division fields.");
  buf.writeln("Such stages in 2025 IRC Limited: "
      "${stageReference.fold<int>(0, (sum, field) => sum + field.stageHits.length)}.");
  buf.writeln("");

  buf.writeln("Qualifying, outside 2025 IRC Limited:");
  if (outside.isEmpty) {
    buf.writeln("  None.");
  }
  else {
    for (final field in outside) {
      _writeField(buf, field);
    }
  }
  buf.writeln("");

  buf.writeln("2025 IRC Limited (the known case):");
  if (reference.isEmpty) {
    buf.writeln("  None matched the name filter and the threshold.");
  }
  else {
    for (final field in reference) {
      _writeField(buf, field);
    }
  }
  buf.writeln("");

  buf.writeln("Every division of a 2025 match whose name contains IRC or International Revolver:");
  if (irc.isEmpty) {
    buf.writeln("  None.");
  }
  else {
    for (final field in irc) {
      _writeField(buf, field, includeUnder90: true, listFinishersAt80: true);
    }
  }
  buf.writeln("");

  buf.writeln("Stages outside 2025 IRC Limited with 3 or more Grandmasters at >= 90% of the stage winner:");
  if (stageOutside.isEmpty) {
    buf.writeln("  None.");
  }
  else {
    for (final field in stageOutside) {
      _writeStageHits(buf, field);
    }
  }
  buf.writeln("");

  buf.writeln("Near misses: exactly 2 Grandmasters at >= 90% of the match winner.");
  if (near.isEmpty) {
    buf.writeln("  None.");
  }
  else {
    for (final field in near) {
      final at90 = field.gmsByPercentage.where((gm) => gm.percentage >= _kThreshold).toList();
      final third = field.gmsByPercentage.length >= 3 ? field.gmsByPercentage[2] : null;
      final thirdText = third == null
          ? "no other Grandmaster scored"
          : "next Grandmaster ${_pct(third.percentage)}% ${third.name}";
      final pair = at90.map((gm) => "${_pct(gm.percentage)}% ${gm.name} (${gm.memberNumber})").join("; ");
      buf.writeln("  ${_ymd(field.date)}  ${field.matchName}  ${field.divisionName}");
      buf.writeln("    $pair");
      buf.writeln("    $thirdText");
    }
  }

  console.print(buf.toString());
}

Future<List<_DivisionField>?> _scoreMatch(DbShootingMatch dbMatch) async {
  if (dbMatch.shootersStoredSeparately) {
    await dbMatch.shooterLinks.load();
  }
  final hydrated = await dbMatch.hydrate();
  if (hydrated.isErr()) {
    return null;
  }
  final match = hydrated.unwrap();
  final irc2025 = _is2025Irc(match.name, match.date);
  final fields = <_DivisionField>[];

  for (final division in match.sport.divisions.values) {
    final filters = FilterSet.forDivision(match.sport, division);
    filters.scoreDQs = false;
    final scores = match.getScoresFromFilters(filters);
    if (scores.isEmpty) {
      continue;
    }

    var finishers = 0;
    final byMember = <String, _GmFinish>{};
    for (final scoreEntry in scores.entries) {
      final entry = scoreEntry.key;
      final score = scoreEntry.value;
      if (!entry.dq && score.ratio > 0) {
        finishers += 1;
      }
      if (entry.dq || entry.classification?.name != icoreGrandmaster.name || score.ratio <= 0) {
        continue;
      }

      final memberKey = _memberKey(entry);
      final finish = _gmFinish(entry, percentage: score.percentage, place: score.place);
      final existing = byMember[memberKey];
      if (existing == null || finish.percentage > existing.percentage) {
        byMember[memberKey] = finish;
      }
    }

    final gms = byMember.values.toList()
      ..sort((a, b) => b.percentage.compareTo(a.percentage));
    final finishersAt80 = <_GmFinish>[];
    if (irc2025) {
      for (final scoreEntry in scores.entries) {
        final entry = scoreEntry.key;
        final score = scoreEntry.value;
        if (entry.dq || score.percentage < 80) {
          continue;
        }
        finishersAt80.add(_gmFinish(entry, percentage: score.percentage, place: score.place));
      }
      finishersAt80.sort((a, b) => b.percentage.compareTo(a.percentage));
    }
    final stageHits = _stageHits(scores);
    fields.add(_DivisionField(
      date: match.date,
      matchName: match.name,
      divisionName: division.name,
      level: dbMatch.matchLevelName ?? "",
      sourceIds: match.sourceIds,
      entries: scores.length,
      finishers: finishers,
      gmsByPercentage: gms,
      finishersAt80: finishersAt80,
      stageHits: stageHits,
      irc2025: irc2025,
      referenceLimited: irc2025 && division.name == icoreLimited.name,
    ));
  }

  return fields;
}

bool _isClassifierDump(DbShootingMatch match) {
  if (match.eventName.startsWith("ICORE Classifier Analysis")) {
    return true;
  }
  return match.sourceIds.any((id) => id.startsWith("ICORE-CS-"));
}

_GmFinish _gmFinish(MatchEntry entry, {required double percentage, required int place}) {
  return _GmFinish(
    name: "${entry.firstName} ${entry.lastName}",
    memberNumber: entry.memberNumber,
    classification: entry.classification?.shortName ?? "",
    percentage: percentage,
    place: place,
    reentry: entry.reentry,
  );
}

String _memberKey(MatchEntry entry) {
  if (entry.memberNumber.isNotEmpty) {
    return entry.memberNumber;
  }
  return "${entry.firstName}|${entry.lastName}|${entry.entryId}";
}

List<_StageHit> _stageHits(Map<MatchEntry, RelativeMatchScore> scores) {
  final gmByStage = <int, Map<String, _GmFinish>>{};
  final anyByStage = <int, Set<String>>{};
  final names = <int, String>{};

  for (final scoreEntry in scores.entries) {
    final entry = scoreEntry.key;
    if (entry.dq) {
      continue;
    }
    final memberKey = _memberKey(entry);
    final isGm = entry.classification?.name == icoreGrandmaster.name;
    for (final stageEntry in scoreEntry.value.stageScores.entries) {
      final stageScore = stageEntry.value;
      if (stageScore.ratio <= 0 || stageScore.percentage < _kThreshold) {
        continue;
      }
      final stage = stageEntry.key;
      if (stage.name.toLowerCase().contains("chrono")) {
        continue;
      }
      names[stage.stageId] = stage.name;
      anyByStage.putIfAbsent(stage.stageId, () => <String>{}).add(memberKey);
      if (!isGm) {
        continue;
      }
      final finish = _gmFinish(entry, percentage: stageScore.percentage, place: stageScore.place);
      final stageMap = gmByStage.putIfAbsent(stage.stageId, () => <String, _GmFinish>{});
      final existing = stageMap[memberKey];
      if (existing == null || finish.percentage > existing.percentage) {
        stageMap[memberKey] = finish;
      }
    }
  }

  final hits = <_StageHit>[];
  for (final stageId in gmByStage.keys) {
    final gms = gmByStage[stageId]!.values.toList()
      ..sort((a, b) => b.percentage.compareTo(a.percentage));
    if (gms.length < 3) {
      continue;
    }
    hits.add(_StageHit(
      stageId: stageId,
      stageName: names[stageId] ?? "Stage $stageId",
      anyClassAt90: anyByStage[stageId]?.length ?? gms.length,
      gmsAt90: gms,
    ));
  }
  hits.sort((a, b) => a.stageId.compareTo(b.stageId));
  return hits;
}

void _writeStageHits(StringBuffer buf, _DivisionField field) {
  buf.writeln("${_ymd(field.date)}  ${field.matchName}  ${field.divisionName}");
  for (final stage in field.stageHits) {
    final names = stage.gmsAt90.map((gm) {
      final number = gm.memberNumber.isEmpty ? "" : " ${gm.memberNumber}";
      return "${_pct(gm.percentage)}% ${gm.name}$number";
    }).join("; ");
    buf.writeln("  Stage ${stage.stageId} ${stage.stageName}: ${stage.gmsAt90.length} Grandmasters (${stage.anyClassAt90} finishers at >= 90%)");
    buf.writeln("    $names");
  }
}

bool _is2025Irc(String name, DateTime date) {
  if (date.year != 2025) {
    return false;
  }
  final lower = name.toLowerCase();
  return lower.contains("irc") || lower.contains("international revolver");
}

void _writeField(StringBuffer buf, _DivisionField field, {bool includeUnder90 = false, bool listFinishersAt80 = false}) {
  final level = field.level.isEmpty ? "" : "  [${field.level}]";
  final tag = field.referenceLimited ? "  [2025 IRC Limited]" : "";
  buf.writeln("${_ymd(field.date)}  ${field.matchName}$level  ${field.divisionName}$tag");
  buf.writeln("  source: ${field.sourceIds.join(", ")}");
  buf.writeln("  finishers ${field.finishers} / entries ${field.entries}, Grandmasters at >= 90%: ${field.over90}");
  for (final gm in field.gmsByPercentage) {
    if (!includeUnder90 && gm.percentage < _kThreshold) {
      continue;
    }
    final reentry = gm.reentry ? " reentry" : "";
    final number = gm.memberNumber.isEmpty ? "" : " (${gm.memberNumber})";
    buf.writeln("    ${_pct(gm.percentage)}%  P${gm.place}  ${gm.classification}  ${gm.name}$number$reentry");
  }
  if (listFinishersAt80) {
    buf.writeln("  All finishers at >= 80%, with stored class:");
    for (final finisher in field.finishersAt80) {
      final number = finisher.memberNumber.isEmpty ? "" : " (${finisher.memberNumber})";
      buf.writeln("    ${_pct(finisher.percentage)}%  P${finisher.place}  ${finisher.classification}  ${finisher.name}$number");
    }
  }
}

String _ymd(DateTime date) {
  final year = date.year.toString().padLeft(4, "0");
  final month = date.month.toString().padLeft(2, "0");
  final day = date.day.toString().padLeft(2, "0");
  return "$year-$month-$day";
}

String _pct(double percentage) => percentage.toStringAsFixed(2);
