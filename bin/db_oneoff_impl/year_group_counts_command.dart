/*
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */

/// Yearly rating-group headcount and entries.
///
/// For each rating group in a project, count:
/// - headcount: shooters with at least one rating event in the year
/// - entries: distinct rated matches those shooters have in the year
///
/// A shooter who is rated in two groups is counted once in each group.
/// Combined groups such as LO/CO are included. Stage events for the same
/// match count as one entry.
///
/// Lady: when on, only ratings with female=true are counted. That flag is
/// set from match entries during rating calculation.
///
/// Launch: dart run bin/db_oneoffs.dart YGC [year] [project] [lady]
/// Example: dart run bin/db_oneoffs.dart YGC 2026 "L2s Main LLR"
///          dart run bin/db_oneoffs.dart YGC 2026 "L2s Main LLR" lady

import "package:collection/collection.dart";
import "package:dart_console/dart_console.dart";
import "package:shooting_sports_analyst/console/labeled_progress_bar.dart";
import "package:shooting_sports_analyst/console/repl.dart";
import "package:shooting_sports_analyst/data/database/analyst_database.dart";
import "package:shooting_sports_analyst/data/database/match/rating_project_database.dart";
import "package:shooting_sports_analyst/data/database/schema/ratings.dart";

import "base.dart";

const String kYearGroupCountsDefaultProjectName = "L2s Main LLR";
const int kYearGroupCountsDefaultYear = 2026;

class YearGroupCountsCommand extends DbOneoffCommand {
  YearGroupCountsCommand(AnalystDatabase db) : super(db);

  @override
  final String key = "YGC";

  @override
  final String title = "Year Group Headcount and Entries";

  @override
  String? get description =>
      "Per rating group: unique shooters with a rating event in a year, "
      "and distinct rated match entries in that year.";

  @override
  List<MenuArgument> get arguments => [
        IntMenuArgument(
          label: "Year",
          required: false,
          defaultValue: kYearGroupCountsDefaultYear,
          description: "Calendar year of rating events to count.",
        ),
        StringMenuArgument(
          label: "Project",
          required: false,
          defaultValue: kYearGroupCountsDefaultProjectName,
          description: "Rating project name.",
        ),
        BoolMenuArgument(
          label: "Lady",
          required: false,
          defaultValue: false,
          description: "Count only ratings marked female.",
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
      year: _arg<int>(arguments, "Year", kYearGroupCountsDefaultYear),
      projectName: _arg<String>(arguments, "Project", kYearGroupCountsDefaultProjectName).trim(),
      ladyOnly: _arg<bool>(arguments, "Lady", false),
    );
  }
}

final class _GroupCounts {
  _GroupCounts(this.group, this.ratings);

  final RatingGroup group;
  final List<DbShooterRating> ratings;
  int get rated => ratings.length;
  int headcount = 0;
  int entries = 0;
  final List<DbShooterRating> activeRatings = [];
}

Future<void> _run(
  AnalystDatabase db,
  Console console, {
  required int year,
  required String projectName,
  required bool ladyOnly,
}) async {
  if (projectName.isEmpty) {
    console.print("Project name is empty.");
    return;
  }

  final project = await db.getRatingProjectByName(projectName);
  if (project == null) {
    console.print("Rating project not found: $projectName");
    return;
  }

  if (!project.dbGroups.isLoaded) {
    await project.dbGroups.load();
  }

  final groups = [...project.groups]..sort((a, b) {
      final o = a.sortOrder.compareTo(b.sortOrder);
      if (o != 0) {
        return o;
      }
      return a.name.compareTo(b.name);
    });
  if (groups.isEmpty) {
    console.print("No rating groups in $projectName.");
    return;
  }

  final matchesInYear = project.matchPointers.where((p) => p.date?.year == year).length;
  final rangeStart = DateTime(year, 1, 1);
  final rangeEnd = DateTime(year, 12, 31, 23, 59, 59);

  final groupCounts = <_GroupCounts>[];
  var totalRatings = 0;
  for (final group in groups) {
    final ratingsRes = project.getRatingsSync(group);
    if (ratingsRes.isErr()) {
      console.print("Skipping ${group.name}; failed to load ratings.");
      continue;
    }
    var ratings = ratingsRes.unwrap();
    if (ladyOnly) {
      ratings = ratings.where((r) => r.female).toList();
    }
    groupCounts.add(_GroupCounts(group, ratings));
    totalRatings += ratings.length;
  }

  if (groupCounts.isEmpty) {
    console.print("No ratings loaded from $projectName.");
    return;
  }

  final bar = LabeledProgressBar(
    maxValue: totalRatings < 1 ? 1 : totalRatings,
    initialLabel: "Scanning ratings for $year…",
  );

  var scanned = 0;
  for (final counts in groupCounts) {
    for (final rating in counts.ratings) {
      scanned++;
      if (scanned == 1 || scanned % 250 == 0 || scanned == totalRatings) {
        bar.tick("Scanning ${counts.group.name}: $scanned / $totalRatings");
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
      final matches = <String>{};
      for (final event in events) {
        if (event.date.year != year) {
          continue;
        }
        if (event.matchId.isEmpty) {
          continue;
        }
        matches.add(event.matchId);
      }
      if (matches.isEmpty) {
        continue;
      }

      counts.headcount++;
      counts.entries += matches.length;
      counts.activeRatings.add(rating);
    }
  }
  bar.complete();

  const groupW = 28;
  const colW = 12;
  String cell(String s, {int w = colW, bool left = false}) =>
      left ? s.padRight(w) : s.padLeft(w);

  String perHead(int entries, int headcount) {
    if (headcount == 0) {
      return "—";
    }
    return (entries / headcount).toStringAsFixed(2);
  }

  final buf = StringBuffer()
    ..writeln("=== Year group headcount and entries, $year ===")
    ..writeln("Project: $projectName")
    ..writeln("Lady only: ${ladyOnly ? "yes" : "no"}")
    ..writeln("Project matches dated in $year: $matchesInYear")
    ..writeln(
      "Headcount: shooters with ≥1 rating event in the group in $year. "
      "Entries: distinct rated matches in that group and year.",
    )
    ..writeln("Combined groups are included. A shooter in two groups counts in each.")
    ..writeln("")
    ..writeln(
      "${cell("Group", w: groupW, left: true)}"
      "${cell("Rated")}"
      "${cell("Headcount")}"
      "${cell("Entries")}"
      "${cell("Per head")}",
    )
    ..writeln("-" * (groupW + colW * 4));

  var sumRated = 0;
  var sumHeadcount = 0;
  var sumEntries = 0;
  final allActive = <DbShooterRating>[];

  for (final counts in groupCounts) {
    sumRated += counts.rated;
    sumHeadcount += counts.headcount;
    sumEntries += counts.entries;
    allActive.addAll(counts.activeRatings);
    buf.writeln(
      "${cell(counts.group.name, w: groupW, left: true)}"
      "${cell("${counts.rated}")}"
      "${cell("${counts.headcount}")}"
      "${cell("${counts.entries}")}"
      "${cell(perHead(counts.entries, counts.headcount))}",
    );
  }

  buf
    ..writeln("-" * (groupW + colW * 4))
    ..writeln(
      "${cell("Sum (not unique)", w: groupW, left: true)}"
      "${cell("$sumRated")}"
      "${cell("$sumHeadcount")}"
      "${cell("$sumEntries")}"
      "${cell(perHead(sumEntries, sumHeadcount))}",
    )
    ..writeln(
      "${cell("Unique people", w: groupW, left: true)}"
      "${cell("")}"
      "${cell("${_uniquePeople(allActive)}")}"
      "${cell("")}"
      "${cell("")}",
    );

  console.print("");
  console.print(buf.toString());
}

int _uniquePeople(List<DbShooterRating> ratings) {
  final parent = <String, String>{};

  String find(String x) {
    final p = parent[x];
    if (p == null || p == x) {
      return x;
    }
    final root = find(p);
    parent[x] = root;
    return root;
  }

  void union(String a, String b) {
    final ra = find(a);
    final rb = find(b);
    if (ra != rb) {
      parent[ra] = rb;
    }
  }

  var anonymous = 0;
  for (final rating in ratings) {
    final nums = [...rating.allPossibleMemberNumbers];
    if (nums.isEmpty) {
      if (rating.memberNumber.isNotEmpty) {
        nums.add(rating.memberNumber);
      }
      else {
        anonymous++;
        continue;
      }
    }
    for (final n in nums) {
      parent.putIfAbsent(n, () => n);
    }
    for (var i = 1; i < nums.length; i++) {
      union(nums.first, nums[i]);
    }
  }

  final roots = <String>{};
  for (final n in parent.keys) {
    roots.add(find(n));
  }
  return roots.length + anonymous;
}
