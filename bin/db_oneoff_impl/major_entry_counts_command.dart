/*
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */

/// Major entry counts: how many matches in a rating project fall in a given
/// year, and how many of them have fewer than N entries.
///
/// "Major" here means "any match in the rating project" (the L2s Main LLR
/// project only holds Level II and above), so this walks the project's match
/// pointers, keeps those dated in the year, and counts entries on each match.
///
/// Entries are counted from the stored match (shooterLinks when shooters are
/// stored separately, otherwise the embedded shooters list), so DQs and
/// re-entries are included, the same as the research MCP server's
/// competitorCount.
///
/// Reports:
/// - matches in the project dated in the year
/// - how many had fewer than N entries
/// - the matches under the threshold (date, entries, level, name)
/// - the smallest and largest matches over it, for context
/// - a count by match level
///
/// Run: dart run bin/db_oneoffs.dart MJR [year] [entries] [project] [list size]
/// Example: dart run bin/db_oneoffs.dart MJR 2026 236

import "package:collection/collection.dart";
import "package:dart_console/dart_console.dart";
import "package:shooting_sports_analyst/console/repl.dart";
import "package:shooting_sports_analyst/data/database/analyst_database.dart";
import "package:shooting_sports_analyst/data/database/match/rating_project_database.dart";
import "package:shooting_sports_analyst/data/database/schema/ratings.dart";

import "base.dart";

const String kMajorsDefaultProjectName = "L2s Main LLR";
const int kMajorsDefaultYear = 2026;
const int kMajorsDefaultEntries = 236;
const int kMajorsDefaultListSize = 10;

class MajorEntryCountsCommand extends DbOneoffCommand {
  MajorEntryCountsCommand(AnalystDatabase db) : super(db);

  @override
  final String key = "MJR";

  @override
  final String title = "Major entry counts";

  @override
  String? get description =>
      "Counts the matches in a rating project dated in a year, and how many had fewer than N entries.";

  @override
  List<MenuArgument> get arguments => [
        IntMenuArgument(
          label: "Year",
          required: false,
          defaultValue: kMajorsDefaultYear,
          description: "Calendar year to count.",
        ),
        IntMenuArgument(
          label: "Entries",
          required: false,
          defaultValue: kMajorsDefaultEntries,
          description: "Count matches with fewer than this many entries.",
        ),
        StringMenuArgument(
          label: "Project",
          required: false,
          defaultValue: kMajorsDefaultProjectName,
          description: "Rating project name.",
        ),
        IntMenuArgument(
          label: "List size",
          required: false,
          defaultValue: kMajorsDefaultListSize,
          description: "How many of the smallest matches at or over the threshold to list for context.",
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
      year: _arg<int>(arguments, "Year", kMajorsDefaultYear),
      threshold: _arg<int>(arguments, "Entries", kMajorsDefaultEntries),
      projectName: _arg<String>(arguments, "Project", kMajorsDefaultProjectName).trim(),
      listSize: _arg<int>(arguments, "List size", kMajorsDefaultListSize),
    );
  }
}

final class _MatchCount {
  _MatchCount(this.pointer, this.entries);

  final MatchPointer pointer;
  final int entries;
}

Future<void> _run(
  AnalystDatabase db,
  Console console, {
  required int year,
  required int threshold,
  required String projectName,
  required int listSize,
}) async {
  final project = await db.getRatingProjectByName(projectName);
  if (project == null) {
    console.print("Rating project not found: $projectName");
    return;
  }

  final inYear = project.matchPointers.where((p) => p.date?.year == year).toList();
  console.print("Project $projectName: ${project.matchPointers.length} matches total, ${inYear.length} dated in $year.");

  final counts = <_MatchCount>[];
  var notFound = 0;
  for (final pointer in inYear) {
    final matchRes = await pointer.getDbMatch(db);
    if (matchRes.isErr()) {
      notFound++;
      console.print("  Could not load ${pointer.name}: ${matchRes.unwrapErr()}");
      continue;
    }
    final match = matchRes.unwrap();
    int entries;
    if (match.shootersStoredSeparately) {
      if (!match.shooterLinks.isLoaded) {
        await match.shooterLinks.load();
      }
      entries = match.shooterLinks.length;
    }
    else {
      entries = match.shooters.length;
    }
    counts.add(_MatchCount(pointer, entries));
  }

  counts.sort((a, b) {
    final c = a.entries.compareTo(b.entries);
    return c != 0 ? c : a.pointer.date!.compareTo(b.pointer.date!);
  });
  final under = counts.where((c) => c.entries < threshold).toList();
  final over = counts.where((c) => c.entries >= threshold).toList();

  String line(_MatchCount c) {
    final d = c.pointer.date!;
    final date = "${d.year}-${d.month.toString().padLeft(2, "0")}-${d.day.toString().padLeft(2, "0")}";
    final level = c.pointer.matchLevelName ?? "?";
    return "  ${c.entries.toString().padLeft(5)}  $date  [$level]  ${c.pointer.name}";
  }

  final levelCounts = <String, int>{};
  for (final c in counts) {
    levelCounts.update(c.pointer.matchLevelName ?? "(no level)", (v) => v + 1, ifAbsent: () => 1);
  }

  final buf = StringBuffer()
    ..writeln("=== Major entry counts, $year ===")
    ..writeln("Matches dated in $year: ${inYear.length} (loaded ${counts.length}, not found $notFound)")
    ..writeln("Fewer than $threshold entries: ${under.length}")
    ..writeln("$threshold or more entries: ${over.length}")
    ..writeln("")
    ..writeln("Matches with fewer than $threshold entries (entries, date, level, name):");
  if (under.isEmpty) {
    buf.writeln("  none");
  }
  for (final c in under) {
    buf.writeln(line(c));
  }
  buf
    ..writeln("")
    ..writeln("Smallest $listSize at or over $threshold:");
  for (final c in over.take(listSize)) {
    buf.writeln(line(c));
  }
  buf
    ..writeln("")
    ..writeln("Largest $listSize:");
  for (final c in counts.reversed.take(listSize)) {
    buf.writeln(line(c));
  }
  buf
    ..writeln("")
    ..writeln("By match level:");
  for (final e in levelCounts.entries.sorted((a, b) => b.value.compareTo(a.value))) {
    buf.writeln("  ${e.value.toString().padLeft(5)}  ${e.key}");
  }
  console.print(buf.toString());
}
