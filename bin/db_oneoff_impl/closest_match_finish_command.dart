/*
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */

/// Closest in-division 1st/2nd finishes since a start year.
/// Single-division rating groups only (excludes LO/CO and other combined groups).
///
/// Launch: dart run bin/db_oneoffs.dart CMF [startYear] [projectName]

import "package:collection/collection.dart";
import "package:dart_console/dart_console.dart";
import "package:shooting_sports_analyst/console/labeled_progress_bar.dart";
import "package:shooting_sports_analyst/console/repl.dart";
import "package:shooting_sports_analyst/data/database/analyst_database.dart";
import "package:shooting_sports_analyst/data/database/match/rating_project_database.dart";
import "package:shooting_sports_analyst/data/sport/scoring/scoring.dart";

import "base.dart";

const String kDefaultLlrProjectName = "L2s Main LLR";
const int kDefaultStartYear = 2024;
const int kMaxListed = 20;

class ClosestMatchFinishCommand extends DbOneoffCommand {
  ClosestMatchFinishCommand(AnalystDatabase db) : super(db);

  @override
  final String key = "CMF";

  @override
  final String title = "Closest Match Finishes";

  @override
  String? get description =>
      "Smallest in-division 1st/2nd gaps since a start year (no combined groups).";

  @override
  List<MenuArgument> get arguments => [
        IntMenuArgument(
          label: "Start year",
          required: false,
          defaultValue: kDefaultStartYear,
          description: "Include matches on or after January 1 of this year.",
        ),
        StringMenuArgument(
          label: "Project name",
          required: false,
          defaultValue: kDefaultLlrProjectName,
        ),
      ];

  @override
  Future<void> executor(Console console, List<MenuArgumentValue> arguments) async {
    final startYear = arguments
            .firstWhereOrNull((a) => a.argument.label == "Start year")
            ?.getAs<int>() ??
        kDefaultStartYear;
    final projectName = arguments
            .firstWhereOrNull((a) => a.argument.label == "Project name")
            ?.getAs<String>()
            .trim() ??
        kDefaultLlrProjectName;

    await _run(
      db,
      console,
      projectName: projectName.isEmpty ? kDefaultLlrProjectName : projectName,
      startYear: startYear,
    );
  }
}

class _Gap {
  _Gap({
    required this.matchName,
    required this.date,
    required this.groupLabel,
    required this.competitors,
    required this.winner,
    required this.second,
    required this.winnerPoints,
    required this.secondPoints,
    required this.secondRatio,
    required this.pointsGap,
  });

  final String matchName;
  final DateTime date;
  final String groupLabel;
  final int competitors;
  final String winner;
  final String second;
  final double winnerPoints;
  final double secondPoints;
  final double secondRatio;
  final double pointsGap;

  String get dateLabel {
    final m = date.month.toString().padLeft(2, "0");
    final d = date.day.toString().padLeft(2, "0");
    return "${date.year}-$m-$d";
  }
}

Future<void> _run(
  AnalystDatabase db,
  Console console, {
  required String projectName,
  required int startYear,
}) async {
  final project = await db.getRatingProjectByName(projectName);
  if (project == null) {
    console.print("Rating project not found: $projectName");
    return;
  }
  if (!project.dbGroups.isLoaded) {
    await project.dbGroups.load();
  }

  final groups = project.groups
      .where((g) => g.divisionNames.length == 1)
      .sorted((a, b) => a.sortOrder.compareTo(b.sortOrder))
      .toList();
  if (groups.isEmpty) {
    console.print("No single-division rating groups in $projectName.");
    return;
  }

  final start = DateTime(startYear, 1, 1);
  final pointers = project.matchPointers.where((ptr) {
    final date = ptr.date;
    if (date == null) {
      return true;
    }
    return !date.isBefore(start);
  }).toList()
    ..sort((a, b) => (a.date ?? DateTime(1970)).compareTo(b.date ?? DateTime(1970)));

  if (pointers.isEmpty) {
    console.print("No matches in $projectName on or after $startYear.");
    return;
  }

  final decided = <_Gap>[];
  final ties = <_Gap>[];
  var loadErrors = 0;
  var hydrateErrors = 0;
  var matchesScored = 0;
  var skippedEarly = 0;

  final bar = LabeledProgressBar(
    maxValue: pointers.length,
    canHaveErrors: true,
    initialLabel: "Scoring 1st/2nd gaps…",
  );

  for (final ptr in pointers) {
    bar.tick(ptr.name);

    final loadRes = await ptr.getDbMatch(db, downloadIfMissing: false);
    if (loadRes.isErr()) {
      bar.error("Load failed: ${ptr.name}");
      loadErrors++;
      continue;
    }
    final dbMatch = loadRes.unwrap();
    if (dbMatch.shootersStoredSeparately) {
      await dbMatch.shooterLinks.load();
    }

    final hydrated = await dbMatch.hydrate();
    if (hydrated.isErr()) {
      bar.error("Hydrate failed: ${ptr.name}");
      hydrateErrors++;
      continue;
    }
    final shootingMatch = hydrated.unwrap();
    if (shootingMatch.date.isBefore(start)) {
      skippedEarly++;
      continue;
    }
    matchesScored++;

    for (final group in groups) {
      final scores = shootingMatch.getScoresFromFilters(group.filters);
      final eligible = <RelativeMatchScore>[];
      for (final entry in scores.entries) {
        final matchEntry = entry.key;
        final rel = entry.value;
        if (matchEntry.dq) {
          continue;
        }
        if (!group.filters.reentries && matchEntry.reentry) {
          continue;
        }
        if (!rel.hasResults || rel.ratio <= 0) {
          continue;
        }
        eligible.add(rel);
      }
      if (eligible.length < 2) {
        continue;
      }

      eligible.sort((a, b) {
        final byRatio = b.ratio.compareTo(a.ratio);
        if (byRatio != 0) {
          return byRatio;
        }
        return a.place.compareTo(b.place);
      });

      final first = eligible[0];
      final second = eligible[1];
      final pointsGap = first.pointsMargin ?? (first.points - second.points).abs();
      final gap = _Gap(
        matchName: shootingMatch.name,
        date: shootingMatch.date,
        groupLabel: group.uiLabel,
        competitors: eligible.length,
        winner: first.shooter.getName(suffixes: false),
        second: second.shooter.getName(suffixes: false),
        winnerPoints: first.points,
        secondPoints: second.points,
        secondRatio: second.ratio,
        pointsGap: pointsGap,
      );

      if (second.ratio >= 1.0 - 1e-12 || pointsGap.abs() < 1e-9) {
        ties.add(gap);
      }
      else {
        decided.add(gap);
      }
    }
  }

  bar.complete();

  decided.sort((a, b) {
    final byRatio = b.secondRatio.compareTo(a.secondRatio);
    if (byRatio != 0) {
      return byRatio;
    }
    return a.pointsGap.compareTo(b.pointsGap);
  });

  final byPoints = [...decided]..sort((a, b) {
    final byPts = a.pointsGap.compareTo(b.pointsGap);
    if (byPts != 0) {
      return byPts;
    }
    return b.secondRatio.compareTo(a.secondRatio);
  });

  final buf = StringBuffer()
    ..writeln("Project: $projectName")
    ..writeln("Window: matches on or after ${start.year}-01-01")
    ..writeln(
      "Groups: single-division only (${groups.map((g) => g.uiLabel).join(", ")})",
    )
    ..writeln(
      "Matches: ${pointers.length} pointers in window, $matchesScored scored, "
      "$skippedEarly before window, $loadErrors load errors, $hydrateErrors hydrate errors",
    )
    ..writeln(
      "Division fields with a 1st and 2nd: ${decided.length + ties.length} "
      "(exact ties: ${ties.length})",
    )
    ..writeln(
      "Gap: 2nd-place ratio vs winner, and winner match-point margin "
      "(pointsMargin, else |winner points − 2nd points|). "
      "Non-DQ, hasResults, reentry filter respected. Ranked by ratio.",
    )
    ..writeln("");

  buf.writeln("=== Closest decided finishes by 2nd-place percent (top $kMaxListed) ===");
  _writeGaps(buf, decided);

  buf.writeln("");
  buf.writeln("=== Closest decided finishes by match points (top $kMaxListed) ===");
  _writeGaps(buf, byPoints);

  if (ties.isNotEmpty) {
    buf.writeln("");
    buf.writeln("=== Exact ties (2nd ratio ~= 100% or 0 match points), ${ties.length} total, showing up to $kMaxListed ===");
    ties.sort((a, b) => a.date.compareTo(b.date));
    _writeGaps(buf, ties);
  }

  console.print(buf.toString());
}

void _writeGaps(StringBuffer buf, List<_Gap> gaps) {
  if (gaps.isEmpty) {
    buf.writeln("  (none)");
    return;
  }
  final listed = gaps.take(kMaxListed);
  for (final g in listed) {
    final pct = (g.secondRatio * 100).toStringAsFixed(4);
    buf.writeln(
      "  ${g.dateLabel}  ${_pad(g.groupLabel, 16)}  n=${g.competitors.toString().padLeft(3)}  "
      "$pct%  Δpts=${g.pointsGap.toStringAsFixed(4)}  "
      "(${g.winnerPoints.toStringAsFixed(3)} / ${g.secondPoints.toStringAsFixed(3)})  "
      "${g.winner} / ${g.second}  ${g.matchName}",
    );
  }
  if (gaps.length > kMaxListed) {
    buf.writeln("  … ${gaps.length - kMaxListed} more");
  }
}

String _pad(String value, int width) {
  if (value.length > width) {
    return value.substring(0, width);
  }
  return value.padRight(width);
}
