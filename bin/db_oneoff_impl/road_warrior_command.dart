/*
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */

/// Road warrior: who shot the most in a rating project in a given year.
///
/// Reports:
/// - yearly leaders by distinct matches
/// - yearly leaders by stages
/// - each month's available stage ceiling, project match count, observed
///   best, and how many people reached that best. A multi-person best is
///   reported as a tie only when it equals the month's available stages.
///   Otherwise the co-leaders are named.
///
/// Identity is merged across single-division groups via normalized
/// allPossibleMemberNumbers, after resolveMemberNumberCorrectionsSync.
/// Placeholder numbers with no digits, such as FR or FOREIGN, are ignored
/// so they cannot glue unrelated shooters together. Combined groups such
/// as LO/CO are skipped so the same match is not counted twice.
///
/// Match counts are distinct match IDs. Stage counts use by-stage rating
/// events when the project is byStage. Match-level projects such as
/// L2s Main LLR store one event per match; stages then come from the LLR
/// event stage field, which is the match stage count. That can include
/// stages a DNF shooter did not complete. Two-gun entries at the same
/// match count as one match; stages are summed per entry.
///
/// Launch: dart run bin/db_oneoffs.dart RW [year] [project] [topN]
/// Example: dart run bin/db_oneoffs.dart RW 2026 "L2s Main LLR" 25

import "package:collection/collection.dart";
import "package:dart_console/dart_console.dart";
import "package:shooting_sports_analyst/console/labeled_progress_bar.dart";
import "package:shooting_sports_analyst/console/repl.dart";
import "package:shooting_sports_analyst/data/database/analyst_database.dart";
import "package:shooting_sports_analyst/data/database/match/rating_project_database.dart";
import "package:shooting_sports_analyst/data/database/schema/ratings.dart";
import "package:shooting_sports_analyst/data/database/schema/ratings/db_rating_event.dart";
import "package:shooting_sports_analyst/data/ranking/deduplication/shooter_deduplicator.dart";

import "base.dart";

const String kRoadWarriorDefaultProjectName = "L2s Main LLR";
const int kRoadWarriorDefaultYear = 2026;
const int kRoadWarriorDefaultTopN = 25;

class RoadWarriorCommand extends DbOneoffCommand {
  RoadWarriorCommand(AnalystDatabase db) : super(db);

  @override
  final String key = "RW";

  @override
  final String title = "Road Warrior";

  @override
  String? get description =>
      "Yearly match and stage leaders, plus each month's stage leader, "
      "merged across single-division groups.";

  @override
  List<MenuArgument> get arguments => [
        IntMenuArgument(
          label: "Year",
          required: false,
          defaultValue: kRoadWarriorDefaultYear,
          description: "Calendar year of rating events to count.",
        ),
        StringMenuArgument(
          label: "Project",
          required: false,
          defaultValue: kRoadWarriorDefaultProjectName,
          description: "Rating project name.",
        ),
        IntMenuArgument(
          label: "Top N",
          required: false,
          defaultValue: kRoadWarriorDefaultTopN,
          description: "How many yearly leaders to list.",
        ),
      ];

  T _arg<T>(List<MenuArgumentValue> arguments, String label, T fallback) {
    final value = arguments.firstWhereOrNull((a) => a.argument.label == label);
    if (value == null) {
      return fallback;
    }
    return value.getAs<T>();
  }

  @override
  Future<void> executor(Console console, List<MenuArgumentValue> arguments) async {
    await _run(
      db,
      console,
      year: _arg<int>(arguments, "Year", kRoadWarriorDefaultYear),
      projectName: _arg<String>(arguments, "Project", kRoadWarriorDefaultProjectName).trim(),
      topN: _arg<int>(arguments, "Top N", kRoadWarriorDefaultTopN),
    );
  }
}

Future<void> _run(
  AnalystDatabase db,
  Console console, {
  required int year,
  required String projectName,
  required int topN,
}) async {
  if (projectName.isEmpty) {
    console.print("Project name is empty.");
    return;
  }
  if (topN < 1) {
    topN = kRoadWarriorDefaultTopN;
  }

  final project = await db.getRatingProjectByName(projectName);
  if (project == null) {
    console.print("Rating project not found: $projectName");
    return;
  }
  if (!project.dbGroups.isLoaded) {
    await project.dbGroups.load();
  }

  final byStage = project.settings.byStage;
  final groups = project.groups
      .where((g) => g.divisionNames.length == 1)
      .sorted((a, b) => a.sortOrder.compareTo(b.sortOrder))
      .toList();
  if (groups.isEmpty) {
    console.print("No single-division groups in $projectName.");
    return;
  }

  final matchStages = <String, int>{};
  final pointerStages = <MatchPointer, int>{};
  final yearPointers = project.matchPointers.where((p) => p.date?.year == year).toList();
  for (final ptr in yearPointers) {
    final matchRes = await ptr.getDbMatch(db, downloadIfMissing: false);
    if (matchRes.isErr()) {
      continue;
    }
    final stages = matchRes.unwrap().stages.length;
    pointerStages[ptr] = stages;
    for (final id in ptr.sourceIds) {
      matchStages[id] = stages;
    }
  }

  final groupedRatings = <RatingGroup, List<DbShooterRating>>{};
  var ratingTotal = 0;
  for (final group in groups) {
    final res = project.getRatingsSync(group);
    if (res.isErr()) {
      console.print("${group.uiLabel}: failed to load ratings.");
      return;
    }
    final ratings = res.unwrap();
    groupedRatings[group] = ratings;
    ratingTotal += ratings.length;
  }

  final idIndex = _PersonIdIndex(project);
  for (final ratings in groupedRatings.values) {
    for (final rating in ratings) {
      idIndex.idFor(rating);
    }
  }

  final rangeStart = DateTime(year, 1, 1);
  final rangeEnd = DateTime(year, 12, 31, 23, 59, 59);
  final people = <int, _Person>{};
  final bar = LabeledProgressBar(
    maxValue: ratingTotal < 1 ? 1 : ratingTotal,
    initialLabel: "Counting $year matches and stages…",
  );

  var scanned = 0;
  for (final entry in groupedRatings.entries) {
    final groupLabel = entry.key.uiLabel;
    for (final rating in entry.value) {
      scanned++;
      if (scanned == 1 || scanned % 250 == 0 || scanned == ratingTotal) {
        bar.tick("Scanning ${entry.key.name}: $scanned / $ratingTotal");
      }
      else {
        bar.tick();
      }

      if (rating.lastSeen.isBefore(rangeStart) || rating.firstSeen.isAfter(rangeEnd)) {
        continue;
      }

      final events = db.getRatingEventsForSync(
        rating,
        after: rangeStart,
        before: rangeEnd,
      );
      if (events.isEmpty) {
        continue;
      }

      final personId = idIndex.idFor(rating);
      final person = people.putIfAbsent(personId, _Person.new);
      person.observe(rating);
      person.divisions.add(groupLabel);

      for (final event in events) {
        if (event.date.year != year) {
          continue;
        }
        if (event.matchId.isEmpty) {
          continue;
        }

        person.matches.add(event.matchId);
        person.matchesByMonth
            .putIfAbsent(event.date.month, () => <String>{})
            .add(event.matchId);

        if (byStage) {
          if (event.stageNumber < 0) {
            continue;
          }
          final stageKey = "${event.matchId}|${event.entryId}|${event.stageNumber}";
          person.stages.add(stageKey);
          person.stagesByMonth
              .putIfAbsent(event.date.month, () => <String>{})
              .add(stageKey);
        }
        else {
          final entryKey = "${event.matchId}|${event.entryId}";
          if (!person.matchEntries.add(entryKey)) {
            continue;
          }
          final credited = _matchLevelStages(event, matchStages);
          person.matchLevelStages += credited;
          person.matchLevelStagesByMonth.update(
            event.date.month,
            (v) => v + credited,
            ifAbsent: () => credited,
          );
        }
      }
    }
  }
  bar.complete();

  final active = people.values.where((p) => p.matches.isNotEmpty).toList();
  final buf = StringBuffer()
    ..writeln("=== Road Warrior, $year ===")
    ..writeln("Project: $projectName")
    ..writeln("By stage: ${byStage ? "yes" : "no"}")
    ..writeln("Project matches dated in $year: ${yearPointers.length}")
    ..writeln("Groups: single-division only (${groups.map((g) => g.uiLabel).join(", ")})")
    ..writeln(
      "Identity: allPossibleMemberNumbers, after member-number corrections; "
      "digitless placeholders ignored",
    )
    ..writeln(
      byStage
          ? "Stages: unique (matchId, entryId, stageNumber) rating events."
          : "Stages: match-level event stage counts. Two-gun entries both count; "
              "a DNF may still be credited the match stage count.",
    )
    ..writeln("Matches: distinct match IDs, so two divisions at one match count once.")
    ..writeln("People with matches: ${active.length}")
    ..writeln("");

  _writeYearLeaders(
    buf,
    title: "Most matches in $year",
    people: active,
    topN: topN,
    byMatches: true,
  );
  buf.writeln("");
  _writeYearLeaders(
    buf,
    title: "Most stages in $year",
    people: active,
    topN: topN,
    byMatches: false,
  );
  buf.writeln("");
  final matchesByMonth = <int, int>{};
  final ceilingByMonth = <int, int>{};
  for (final ptr in yearPointers) {
    matchesByMonth.update(ptr.date!.month, (v) => v + 1, ifAbsent: () => 1);
    final stages = pointerStages[ptr];
    if (stages != null) {
      ceilingByMonth.update(ptr.date!.month, (v) => v + stages, ifAbsent: () => stages);
    }
  }
  _writeMonthLeaders(
    buf,
    year: year,
    people: active,
    matchesByMonth: matchesByMonth,
    ceilingByMonth: ceilingByMonth,
  );

  console.print(buf.toString());
}

int _matchLevelStages(DbRatingEvent event, Map<String, int> matchStages) {
  if (event.intData.isNotEmpty && event.intData.first > 0) {
    return event.intData.first;
  }
  return matchStages[event.matchId] ?? 0;
}

void _writeYearLeaders(
  StringBuffer buf, {
  required String title,
  required List<_Person> people,
  required int topN,
  required bool byMatches,
}) {
  final ranked = [...people]..sort((a, b) {
      final primary = byMatches
          ? b.matchCount.compareTo(a.matchCount)
          : b.stageCount.compareTo(a.stageCount);
      if (primary != 0) {
        return primary;
      }
      final secondary = byMatches
          ? b.stageCount.compareTo(a.stageCount)
          : b.matchCount.compareTo(a.matchCount);
      if (secondary != 0) {
        return secondary;
      }
      return a.name.compareTo(b.name);
    });
  final listed = ranked.take(topN).toList();

  buf.writeln("--- $title ---");
  buf.writeln(
    "${"#".padLeft(3)}  "
    "${"Mtch".padLeft(4)}  "
    "${"Stages".padLeft(6)}  "
    "${"Name".padRight(28)}  "
    "${"Member #".padRight(12)}  "
    "Divisions",
  );
  buf.writeln("-" * 100);
  if (listed.isEmpty) {
    buf.writeln("  (none)");
    return;
  }
  for (var i = 0; i < listed.length; i++) {
    final person = listed[i];
    buf.writeln(
      "${"${i + 1}".padLeft(3)}  "
      "${"${person.matchCount}".padLeft(4)}  "
      "${"${person.stageCount}".padLeft(6)}  "
      "${_fit(person.name, 28).padRight(28)}  "
      "${_fit(person.memberNumber, 12).padRight(12)}  "
      "${person.divisionList}",
    );
  }
}

void _writeMonthLeaders(
  StringBuffer buf, {
  required int year,
  required List<_Person> people,
  required Map<int, int> matchesByMonth,
  required Map<int, int> ceilingByMonth,
}) {
  buf.writeln("--- Stage leaders by month, $year ---");
  buf.writeln(
    "Ceil is the sum of stages on that month's project matches. "
    "A multi-person best is a tie only when Best equals Ceil.",
  );
  buf.writeln(
    "${"Month".padRight(8)}  "
    "${"Mtch".padLeft(4)}  "
    "${"Ceil".padLeft(4)}  "
    "${"Best".padLeft(4)}  "
    "${"Tied".padLeft(4)}  "
    "Leader",
  );
  buf.writeln("-" * 100);

  var any = false;
  for (var month = 1; month <= 12; month++) {
    final rows = people
        .where((p) => p.stageCountInMonth(month) > 0)
        .toList()
      ..sort((a, b) {
        final byStages = b.stageCountInMonth(month).compareTo(a.stageCountInMonth(month));
        if (byStages != 0) {
          return byStages;
        }
        final byMatches = b.matchCountInMonth(month).compareTo(a.matchCountInMonth(month));
        if (byMatches != 0) {
          return byMatches;
        }
        return a.name.compareTo(b.name);
      });
    if (rows.isEmpty) {
      continue;
    }
    any = true;
    final best = rows.first.stageCountInMonth(month);
    final leaders = rows.where((p) => p.stageCountInMonth(month) == best).toList();
    final label = "$year-${month.toString().padLeft(2, "0")}";
    final monthMatches = matchesByMonth[month] ?? 0;
    final ceiling = ceilingByMonth[month] ?? 0;
    final ceilingTie = leaders.length > 1 && best == ceiling;
    String leaderText;
    if (leaders.length == 1) {
      final person = leaders.first;
      leaderText = "${person.name} (${person.memberNumber})  "
          "${person.matchCountInMonth(month)} mtch  "
          "${person.divisionList}";
    }
    else if (ceilingTie) {
      leaderText = "(tie)";
    }
    else {
      leaderText = "(co-leaders)";
    }
    buf.writeln(
      "${label.padRight(8)}  "
      "${"$monthMatches".padLeft(4)}  "
      "${"$ceiling".padLeft(4)}  "
      "${"$best".padLeft(4)}  "
      "${"${leaders.length}".padLeft(4)}  "
      "$leaderText",
    );
    if (leaders.length > 1 && !ceilingTie) {
      for (final person in leaders) {
        buf.writeln(
          "${"".padRight(8)}  "
          "${"".padLeft(4)}  "
          "${"".padLeft(4)}  "
          "${"".padLeft(4)}  "
          "${"".padLeft(4)}  "
          "${person.name} (${person.memberNumber})  "
          "${person.matchCountInMonth(month)} mtch  "
          "${person.divisionList}",
        );
      }
    }
  }
  if (!any) {
    buf.writeln("  (none)");
  }
}

String _fit(String value, int width) {
  if (value.length <= width) {
    return value;
  }
  if (width <= 1) {
    return value.substring(0, width);
  }
  return "${value.substring(0, width - 1)}…";
}

class _Person {
  String name = "";
  String memberNumber = "";
  DateTime lastSeen = DateTime.fromMillisecondsSinceEpoch(0);
  final Set<String> matches = {};
  final Set<String> stages = {};
  final Set<String> matchEntries = {};
  final Set<String> divisions = {};
  final Map<int, Set<String>> matchesByMonth = {};
  final Map<int, Set<String>> stagesByMonth = {};
  int matchLevelStages = 0;
  final Map<int, int> matchLevelStagesByMonth = {};

  int get matchCount => matches.length;
  int get stageCount => stages.isNotEmpty ? stages.length : matchLevelStages;

  int matchCountInMonth(int month) => matchesByMonth[month]?.length ?? 0;

  int stageCountInMonth(int month) {
    final byStage = stagesByMonth[month];
    if (byStage != null) {
      return byStage.length;
    }
    return matchLevelStagesByMonth[month] ?? 0;
  }

  String get divisionList {
    final list = divisions.toList()..sort();
    return list.join(", ");
  }

  void observe(DbShooterRating rating) {
    if (rating.lastSeen.isAfter(lastSeen) || name.isEmpty) {
      lastSeen = rating.lastSeen;
      name = rating.getName(suffixes: false);
      memberNumber = rating.memberNumber;
    }
  }
}

Iterable<String> _numberKeys(DbRatingProject project, DbShooterRating rating) sync* {
  final seen = <String>{};
  final name = rating.getName(suffixes: false);
  final processNumber = project.sport.shooterDeduplicator?.processNumber
      ?? ShooterDeduplicator.normalizeNumberBasic;
  for (final raw in [
    rating.memberNumber,
    ...rating.knownMemberNumbers,
    ...rating.allPossibleMemberNumbers,
  ]) {
    final t = raw.trim();
    if (t.isEmpty || t == "(invalid)") {
      continue;
    }
    final processed = processNumber(t);
    final corrected = project.resolveMemberNumberCorrectionsSync(
      name: name,
      memberNumber: processed.isEmpty ? t : processed,
    );
    final key = ShooterDeduplicator.normalizeNumberBasic(corrected);
    // Digitless tokens such as FR, FOREIGN, A, and TY are placeholders.
    // Using them as identity keys merges unrelated shooters.
    if (key.isEmpty || !RegExp(r"[0-9]").hasMatch(key) || !seen.add(key)) {
      continue;
    }
    yield key;
  }
}

/// Stable person IDs across division rows via shared number keys.
class _PersonIdIndex {
  _PersonIdIndex(this.project);

  final DbRatingProject project;
  final Map<String, int> _keyToId = {};
  final Map<int, int> _redirect = {};
  var _nextId = 0;

  int _root(int id) {
    var cur = id;
    while (_redirect.containsKey(cur)) {
      cur = _redirect[cur]!;
    }
    return cur;
  }

  int idFor(DbShooterRating rating) {
    final keys = _numberKeys(project, rating).toList();
    if (keys.isEmpty) {
      return _nextId++;
    }

    final found = <int>{};
    for (final k in keys) {
      final existing = _keyToId[k];
      if (existing != null) {
        found.add(_root(existing));
      }
    }

    late final int id;
    if (found.isEmpty) {
      id = _nextId++;
    }
    else {
      id = found.first;
      for (final other in found.skip(1)) {
        if (other != id) {
          _redirect[other] = id;
        }
      }
    }

    for (final k in keys) {
      _keyToId[k] = id;
    }
    return id;
  }
}
