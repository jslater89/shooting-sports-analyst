/*
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */

/// Florida Triple Crown: competitors who win the same division at the North
/// Florida Section, the South Florida Section, and the Florida State
/// Championship within one winter offseason.
///
/// A season is named by the year it starts in: season 2025 runs from
/// Sep 1, 2025 to Apr 30, 2026 (2025-26). The three matches usually fall
/// between October and March; the window is padded a month on each side.
///
/// Match identification is by name, inside the season window:
///   - State: "Florida State" (USPSA only, via the project).
///   - South: "South Florida Section" or "S Florida Section", plus the
///     SFS-named section matches (2018 SFS Custom Gun Classic, 2019 SFS
///     Hi Cap Championship).
///   - North: "North Florida Section", or a bare "Florida Section" that is
///     not South (2020 and 2021 North used the bare name). The 2017 Florida
///     Section Championship is treated as North.
/// The selected matches are printed for each season so the picks can be
/// checked by eye.
///
/// Launch: dart run bin/db_oneoffs.dart FTC [seasonStartYear] [project]
/// Example: FTC 2025          # 2025-26 season
///          FTC 0             # every season the project covers

import "package:collection/collection.dart";
import "package:dart_console/dart_console.dart";
import "package:shooting_sports_analyst/console/labeled_progress_bar.dart";
import "package:shooting_sports_analyst/console/repl.dart";
import "package:shooting_sports_analyst/data/database/analyst_database.dart";
import "package:shooting_sports_analyst/data/database/match/rating_project_database.dart";
import "package:shooting_sports_analyst/data/database/schema/ratings.dart";
import "package:shooting_sports_analyst/data/sport/scoring/scoring.dart";
import "package:shooting_sports_analyst/data/sport/shooter/shooter.dart";

import "base.dart";

const String _kDefaultProjectName = "L2s Main LLR";

/// Season window, relative to the season start year Y: [Y-09-01, (Y+1)-05-01).
const int _kSeasonStartMonth = 9;
const int _kSeasonEndMonthExclusive = 5;

final RegExp _kStatePattern = RegExp(r"Florida\s+State\b", caseSensitive: false);
final RegExp _kSouthPattern = RegExp(r"\b(South|S\.?)\s+Florida\s+Section", caseSensitive: false);
final RegExp _kSfsPattern = RegExp(r"\bSFS\b", caseSensitive: false);
final RegExp _kNorthPattern = RegExp(r"\b(North|N\.?)\s+Florida\s+Section", caseSensitive: false);
final RegExp _k2017FloridaSectionPattern = RegExp(r"\b2017\s+Florida\s+Section\b", caseSensitive: false);
final RegExp _kBareSectionPattern = RegExp(r"Florida\s+Section", caseSensitive: false);
final RegExp _kExcludePattern = RegExp(
  r"\b(IDPA|steel|multi-?gun|3-?gun|rifle|shotgun|PCSL)\b",
  caseSensitive: false,
);

enum _Leg {
  north("North Florida Section"),
  south("South Florida Section"),
  state("Florida State Championship");

  const _Leg(this.label);
  final String label;
}

class FloridaTripleCrownCommand extends DbOneoffCommand {
  FloridaTripleCrownCommand(AnalystDatabase db) : super(db);

  @override
  final String key = "FTC";

  @override
  final String title = "Florida Triple Crown";

  @override
  String? get description =>
      "Same-division winners of the North Florida Section, South Florida Section, "
      "and Florida State Championship in one winter season (Y to Y+1).";

  @override
  List<MenuArgument> get arguments => [
        IntMenuArgument(
          label: "Season start year",
          required: false,
          defaultValue: _lastCompletedSeason(),
          description: "Y for the Y-(Y+1) winter season (default: last completed). "
              "0 runs every season.",
        ),
        StringMenuArgument(
          label: "Project name",
          required: false,
          defaultValue: _kDefaultProjectName,
          description: "USPSA rating project whose matches and groups to use.",
        ),
      ];

  @override
  Future<void> executor(Console console, List<MenuArgumentValue> arguments) async {
    final year = arguments
            .firstWhereOrNull((a) => a.argument.label == "Season start year")
            ?.getAs<int>() ??
        _lastCompletedSeason();
    var projectName = arguments
            .firstWhereOrNull((a) => a.argument.label == "Project name")
            ?.getAs<String>()
            .trim() ??
        _kDefaultProjectName;
    if (projectName.isEmpty) {
      projectName = _kDefaultProjectName;
    }
    await _run(db, console, projectName: projectName, seasonYear: year);
  }
}

class _Season {
  _Season(this.startYear);

  final int startYear;
  final Map<_Leg, List<MatchPointer>> candidates = {
    for (final leg in _Leg.values) leg: [],
  };
  final Map<_Leg, MatchPointer> picks = {};
  final List<String> warnings = [];

  String get label => "$startYear-${((startYear + 1) % 100).toString().padLeft(2, "0")}";
  DateTime get start => DateTime(startYear, _kSeasonStartMonth, 1);
  DateTime get end => DateTime(startYear + 1, _kSeasonEndMonthExclusive, 1);

  bool contains(DateTime d) => !d.isBefore(start) && d.isBefore(end);
}

class _Winner {
  _Winner({required this.identity, required this.competitors});

  final Shooter identity;
  final int competitors;

  String get memberNumber => identity.memberNumber;
  String get name => identity.getName(suffixes: false);
}

Future<void> _run(
  AnalystDatabase db,
  Console console, {
  required String projectName,
  required int seasonYear,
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

  final floridaPointers = project.matchPointers
      .where((p) => p.date != null)
      .where((p) => !_kExcludePattern.hasMatch(p.name))
      .where((p) => _classify(p.name) != null)
      .toList()
    ..sort((a, b) => a.date!.compareTo(b.date!));

  if (floridaPointers.isEmpty) {
    console.print("No Florida section or state matches in $projectName.");
    return;
  }

  // Build seasons.
  final List<int> seasonYears;
  if (seasonYear > 0) {
    seasonYears = [seasonYear];
  }
  else {
    final years = floridaPointers.map((p) => _seasonYearFor(p.date!)).toSet().toList()..sort();
    seasonYears = years;
  }

  final seasons = <_Season>[];
  for (final y in seasonYears) {
    final season = _Season(y);
    for (final ptr in floridaPointers) {
      if (!season.contains(ptr.date!)) {
        continue;
      }
      final (leg, specific) = _classify(ptr.name)!;
      // Specific names (explicit North) go ahead of the bare fallback.
      if (specific) {
        season.candidates[leg]!.insert(0, ptr);
      }
      else {
        season.candidates[leg]!.add(ptr);
      }
    }
    for (final leg in _Leg.values) {
      final c = season.candidates[leg]!;
      if (c.isEmpty) {
        season.warnings.add("no ${leg.label} found");
        continue;
      }
      season.picks[leg] = c.first;
      if (c.length > 1) {
        season.warnings.add(
          "${c.length} ${leg.label} candidates; using \"${_clean(c.first.name)}\"",
        );
      }
    }
    seasons.add(season);
  }

  final header = StringBuffer()
    ..writeln("Project: $projectName")
    ..writeln("Season window: Sep 1 Y to Apr 30 Y+1")
    ..writeln("Groups: single-division only (${groups.map((g) => g.uiLabel).join(", ")})")
    ..writeln("Winner: place 1 after getScoresFromFilters (non-DQ, respect reentry filter)")
    ..writeln("Identity: rating lookup with member number corrections, "
        "then equalsShooter(allPossibleMemberNumbers: true)")
    ..writeln("");
  for (final season in seasons) {
    header.writeln("Season ${season.label}:");
    for (final leg in _Leg.values) {
      final ptr = season.picks[leg];
      final line = ptr == null
          ? "(missing)"
          : "${_date(ptr.date!)}  ${_clean(ptr.name)}";
      header.writeln("  ${leg.label.padRight(28)}  $line");
    }
    for (final w in season.warnings) {
      header.writeln("  ! $w");
    }
  }
  header.writeln("");
  console.print(header.toString());

  // Load winners for every picked match.
  final toLoad = seasons
      .expand((s) => s.picks.values)
      .toSet()
      .toList();
  final winnersByMatch = <MatchPointer, Map<String, List<_Winner>>>{};
  var loadErrors = 0;

  final bar = LabeledProgressBar(
    maxValue: toLoad.length,
    canHaveErrors: true,
    initialLabel: "Loading Florida matches…",
  );
  for (final ptr in toLoad) {
    bar.tick(_clean(ptr.name));
    final winners = await _matchWinners(db, project, groups, ptr);
    if (winners == null) {
      bar.error("Load failed: ${_clean(ptr.name)}");
      loadErrors++;
      continue;
    }
    winnersByMatch[ptr] = winners;
  }
  bar.complete();

  final report = StringBuffer();
  final crowns = <String>[];

  for (final season in seasons) {
    report.writeln("=== Season ${season.label} ===");
    final complete = _Leg.values.every(
      (leg) => season.picks[leg] != null && winnersByMatch.containsKey(season.picks[leg]),
    );
    if (!complete) {
      report.writeln("  Incomplete: not all three matches available; "
          "listing what is there.");
    }

    for (final group in groups) {
      final label = group.uiLabel;
      final legWinners = <_Leg, List<_Winner>>{};
      for (final leg in _Leg.values) {
        final ptr = season.picks[leg];
        if (ptr == null) {
          continue;
        }
        final w = winnersByMatch[ptr]?[label];
        if (w != null && w.isNotEmpty) {
          legWinners[leg] = w;
        }
      }
      if (legWinners.isEmpty) {
        continue;
      }

      // Tally legs won per person.
      final people = <_Winner>[];
      final legsWon = <_Winner, List<_Leg>>{};
      for (final MapEntry(key: leg, value: ws) in legWinners.entries) {
        for (final w in ws) {
          final existing = people.firstWhereOrNull(
            (p) => p.identity.equalsShooter(w.identity, allPossibleMemberNumbers: true),
          );
          final key = existing ?? w;
          if (existing == null) {
            people.add(w);
          }
          legsWon.putIfAbsent(key, () => []).add(leg);
        }
      }

      final cells = _Leg.values.map((leg) {
        final ws = legWinners[leg];
        if (ws == null) {
          return "${_short(leg)}: —";
        }
        return "${_short(leg)}: ${ws.map((w) => "${w.name} (${ws.first.competitors})").join(" / ")}";
      }).join("   ");

      final triple = people.where((p) => legsWon[p]!.toSet().length == 3).toList();
      final twoOfThree = people.where((p) => legsWon[p]!.toSet().length == 2).toList();

      final marker = triple.isNotEmpty ? "★" : (twoOfThree.isNotEmpty ? "·" : " ");
      report.writeln("  $marker ${label.padRight(20)} $cells");
      for (final p in triple) {
        report.writeln("      TRIPLE CROWN: ${p.name} (${p.memberNumber})");
        crowns.add("${season.label}  ${label.padRight(20)}  ${p.name} (${p.memberNumber})");
      }
      for (final p in twoOfThree) {
        final legs = legsWon[p]!.toSet().map(_short).join("+");
        report.writeln("      2 of 3: ${p.name} (${p.memberNumber}) — $legs");
      }
    }
    report.writeln("");
  }

  report.writeln("=== Triple Crowns (${crowns.length}) ===");
  if (crowns.isEmpty) {
    report.writeln("  (none)");
  }
  else {
    for (final c in crowns) {
      report.writeln("  $c");
    }
  }
  report.writeln("");
  report.writeln("Processed ${toLoad.length} matches ($loadErrors load errors).");
  report.writeln("Winner lists show (division entrants) after each name.");

  console.print(report.toString());
}

/// Returns the leg and whether the name matched a specific (non-fallback)
/// pattern, or null if the match is not a Triple Crown leg.
(_Leg, bool)? _classify(String name) {
  if (_kStatePattern.hasMatch(name)) {
    return (_Leg.state, true);
  }
  if (_kSouthPattern.hasMatch(name) || _kSfsPattern.hasMatch(name)) {
    return (_Leg.south, true);
  }
  if (_kNorthPattern.hasMatch(name) || _k2017FloridaSectionPattern.hasMatch(name)) {
    return (_Leg.north, true);
  }
  if (_kBareSectionPattern.hasMatch(name)) {
    return (_Leg.north, false);
  }
  return null;
}

/// Start year of the most recent season whose window has closed.
int _lastCompletedSeason() {
  final now = DateTime.now();
  return now.month >= _kSeasonEndMonthExclusive ? now.year - 1 : now.year - 2;
}

int _seasonYearFor(DateTime d) => d.month >= _kSeasonStartMonth ? d.year : d.year - 1;

Future<Map<String, List<_Winner>>?> _matchWinners(
  AnalystDatabase db,
  DbRatingProject project,
  List<RatingGroup> groups,
  MatchPointer ptr,
) async {
  final loadRes = await ptr.getDbMatch(db, downloadIfMissing: false);
  if (loadRes.isErr()) {
    return null;
  }
  final dbMatch = loadRes.unwrap();
  if (dbMatch.shootersStoredSeparately) {
    await dbMatch.shooterLinks.load();
  }
  final hydrated = await dbMatch.hydrate();
  if (hydrated.isErr()) {
    return null;
  }
  final match = hydrated.unwrap();

  final out = <String, List<_Winner>>{};
  for (final group in groups) {
    final scores = match.getScoresFromFilters(group.filters);
    final eligible = <MapEntry<MatchEntry, RelativeMatchScore>>[];
    for (final entry in scores.entries) {
      if (entry.key.dq) {
        continue;
      }
      if (!group.filters.reentries && entry.key.reentry) {
        continue;
      }
      eligible.add(entry);
    }
    if (eligible.isEmpty) {
      continue;
    }

    final top = eligible.where((e) => e.value.place == 1).toList();
    if (top.isEmpty) {
      eligible.sort((a, b) => a.value.place.compareTo(b.value.place));
      top.add(eligible.first);
    }

    out[group.uiLabel] = [
      for (final e in top)
        _Winner(
          identity: _identity(db, project, group, e.key),
          competitors: eligible.length,
        ),
    ];
  }
  return out;
}

Shooter _identity(
  AnalystDatabase db,
  DbRatingProject project,
  RatingGroup group,
  MatchEntry entry,
) {
  final dbRating = _lookupRating(db, project, group, entry);
  if (dbRating != null) {
    return project.wrapDbRatingSync(dbRating);
  }
  return entry;
}

Iterable<String> _memberNumberCandidates(MatchEntry entry) sync* {
  final seen = <String>{};
  for (final candidate in [
    entry.memberNumber,
    entry.originalMemberNumber,
    ...entry.knownMemberNumbers,
  ]) {
    final t = candidate.trim();
    if (t.isEmpty || t == "(invalid)") {
      continue;
    }
    if (seen.add(t)) {
      yield t;
    }
  }
}

DbShooterRating? _lookupRating(
  AnalystDatabase db,
  DbRatingProject project,
  RatingGroup group,
  MatchEntry entry,
) {
  final processNumber = project.sport.shooterDeduplicator?.processNumber
      ?? Shooter.normalizeNumber;
  final lookupNumbers = <String>{};
  for (final mn in _memberNumberCandidates(entry)) {
    lookupNumbers.add(mn);
    final processed = processNumber(mn);
    if (processed.isNotEmpty) {
      lookupNumbers.add(processed);
      final corrected = project.resolveMemberNumberCorrectionsSync(
        name: entry.name,
        memberNumber: processed,
      );
      if (corrected != processed) {
        lookupNumbers.add(corrected);
      }
    }
  }
  for (final mn in lookupNumbers) {
    final dbRating = db.maybeKnownShooterSync(
      project: project,
      group: group,
      memberNumber: mn,
      usePossibleMemberNumbers: true,
    );
    if (dbRating != null) {
      return dbRating;
    }
  }
  return null;
}

String _short(_Leg leg) => switch (leg) {
      _Leg.north => "N",
      _Leg.south => "S",
      _Leg.state => "State",
    };

String _date(DateTime d) => d.toIso8601String().split("T").first;

String _clean(String name) => name.replaceAll(RegExp(r"\s+"), " ").trim();
