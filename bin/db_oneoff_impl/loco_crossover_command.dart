/*
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */

/// LO/CO division crossover: among shooters in the combined LO/CO rating group
/// with at least N distinct matches in a given year (default 2 matches in 2026),
/// how many entered more than one division?
///
/// The LO/CO group holds one rating per person across all of its divisions, so
/// the per-shooter division is not on the rating. It is read from the match
/// entry each rating event points at (matchId + entryId), the same way the
/// research MCP server resolves it.
///
/// Raw entry divisions are coalesced through the sport's configured division
/// maps: same-sport divisions resolve through Sport.divisions.lookupByName
/// (which honors alternateNames, e.g. "Production Optics" -> Carry Optics),
/// and entries from a linked sport (e.g. IPSC) go through the SportLink into
/// the group's sport via targetCompatibleDivision. The crossover count uses
/// the coalesced LO / CO equivalents; the raw division strings are reported
/// too, so you can see what was folded together.
///
/// Reports:
/// - shooters with ≥1 and ≥N distinct matches in the year
/// - of those, how many entered both LO and CO equivalents ("crossovers")
/// - how many entered ≥2 distinct raw division strings, for comparison
/// - a breakdown by the exact set of coalesced and raw divisions entered
/// - the shooters with at least K distinct raw divisions (default 4)
/// - an optional CSV with one row per qualifying shooter
///
/// Counting is by distinct match id, so a shooter who entered two divisions in
/// the same match still counts one match (and both divisions).
///
/// Run: dart run bin/db_oneoffs.dart LCX

import "dart:io";

import "package:collection/collection.dart";
import "package:dart_console/dart_console.dart";
import "package:shooting_sports_analyst/console/repl.dart";
import "package:shooting_sports_analyst/data/database/analyst_database.dart";
import "package:shooting_sports_analyst/data/database/match/rating_project_database.dart";
import "package:shooting_sports_analyst/data/database/schema/ratings.dart";
import "package:shooting_sports_analyst/data/sport/builtins/links/registry.dart";
import "package:shooting_sports_analyst/data/sport/builtins/registry.dart";
import "package:shooting_sports_analyst/data/sport/builtins/uspsa.dart";
import "package:shooting_sports_analyst/data/sport/sport.dart";

import "base.dart";

const String kDefaultLlrProjectName = "L2s Main LLR";
const String kLoCoGroupUuid = "uspsa-lo-co";
const int kDefaultYear = 2026;
const int kDefaultMinMatches = 2;
const int kDefaultListMinRawDivisions = 4;

class LocoCrossoverCommand extends DbOneoffCommand {
  LocoCrossoverCommand(AnalystDatabase db) : super(db);

  @override
  final String key = "LCX";

  @override
  final String title = "LO/CO division crossover";

  @override
  String? get description =>
      "Counts LO/CO shooters with at least N matches in a year who entered more than one division "
      "(and specifically both Limited Optics and Carry Optics).";

  @override
  List<MenuArgument> get arguments => [
        StringMenuArgument(
          label: "Project",
          required: false,
          defaultValue: kDefaultLlrProjectName,
          description: "Rating project name.",
        ),
        IntMenuArgument(
          label: "Year",
          required: false,
          defaultValue: kDefaultYear,
          description: "Calendar year to count.",
        ),
        IntMenuArgument(
          label: "Min matches",
          required: false,
          defaultValue: kDefaultMinMatches,
          description: "Distinct rated matches in the year needed to be counted.",
        ),
        IntMenuArgument(
          label: "List min raw divisions",
          required: false,
          defaultValue: kDefaultListMinRawDivisions,
          description: "List shooters who entered at least this many distinct raw divisions.",
        ),
        StringMenuArgument(
          label: "CSV",
          required: false,
          defaultValue: "",
          description: "Optional path; writes one row per qualifying shooter.",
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
      projectName: _arg<String>(arguments, "Project", kDefaultLlrProjectName).trim(),
      year: _arg<int>(arguments, "Year", kDefaultYear),
      minMatches: _arg<int>(arguments, "Min matches", kDefaultMinMatches),
      listMinRaw: _arg<int>(arguments, "List min raw divisions", kDefaultListMinRawDivisions),
      csvPath: _arg<String>(arguments, "CSV", "").trim(),
    );
  }
}

final class _Row {
  _Row(this.rating, this.matches, this.rawDivisions, this.coalesced);

  final DbShooterRating rating;
  final Set<String> matches;

  /// Raw entry division names, tagged with the match's sport when it is not
  /// the group's sport (e.g. "ipsc:Production Optics").
  final Set<String> rawDivisions;

  /// Divisions after mapping into the group's sport. Entries that don't map
  /// are kept under their raw tag so they are visible rather than dropped.
  final Set<String> coalesced;
}

/// Entry division info for one match: the match's sport and entryId -> division name.
final class _MatchDivisions {
  _MatchDivisions(this.sportName, this.byEntry);

  final String sportName;
  final Map<int, String> byEntry;
}

Future<void> _run(
  AnalystDatabase db,
  Console console, {
  required String projectName,
  required int year,
  required int minMatches,
  required int listMinRaw,
  required String csvPath,
}) async {
  final project = await db.getRatingProjectByName(projectName);
  if (project == null) {
    console.print("Rating project not found: $projectName");
    return;
  }
  if (!project.dbGroups.isLoaded) {
    await project.dbGroups.load();
  }
  final group = project.groups.firstWhereOrNull((g) => g.uuid == kLoCoGroupUuid);
  if (group == null) {
    console.print("Project $projectName has no group $kLoCoGroupUuid.");
    return;
  }
  final ratingsRes = project.getRatingsSync(group);
  if (ratingsRes.isErr()) {
    console.print("Failed to load ratings for ${group.name}: ${ratingsRes.unwrapErr()}");
    return;
  }
  final ratings = ratingsRes.unwrap();

  final rangeStart = DateTime(year, 1, 1);
  final rangeEnd = DateTime(year, 12, 31, 23, 59, 59);

  final targetSport = group.sport;

  // matchId -> sport and (entryId -> division name). Built once per match.
  final divisionByMatch = <String, _MatchDivisions>{};
  var missingMatches = 0;
  var missingEntries = 0;
  final unmapped = <String>{};

  Future<_MatchDivisions?> divisionsFor(String matchId) async {
    final cached = divisionByMatch[matchId];
    if (cached != null) {
      return cached;
    }
    final match = await db.getMatchByAnySourceId([matchId]);
    if (match == null) {
      missingMatches++;
      return null;
    }
    final map = <int, String>{};
    if (match.shootersStoredSeparately) {
      if (!match.shooterLinks.isLoaded) {
        await match.shooterLinks.load();
      }
      for (final e in match.shooterLinks) {
        final d = e.divisionName;
        if (d != null) {
          map[e.entryId] = d;
        }
      }
    }
    else {
      for (final e in match.shooters) {
        final d = e.divisionName;
        if (d != null) {
          map[e.entryId] = d;
        }
      }
    }
    final result = _MatchDivisions(match.sportName, map);
    divisionByMatch[matchId] = result;
    return result;
  }

  // Mapping (sportName, divisionName) -> coalesced division name in the
  // group's sport, or null when no mapping exists.
  final coalesceCache = <String, String?>{};
  String? coalesce(String sportName, String divisionName) {
    return coalesceCache.putIfAbsent("$sportName\u0000$divisionName", () {
      final sourceSport = SportRegistry().lookup(sportName);
      if (sourceSport == null) {
        return null;
      }
      final division = sourceSport.divisions.lookupByName(divisionName);
      if (division == null) {
        return null;
      }
      if (sourceSport.name == targetSport.name) {
        return division.name;
      }
      final link = SportLinkRegistry().linkFor(source: sourceSport, target: targetSport);
      return link?.targetCompatibleDivision(division)?.name;
    });
  }

  console.print("Scanning ${ratings.length} ratings in ${group.name} for $year...");

  var anyInYear = 0;
  final qualifying = <_Row>[];
  var processed = 0;
  for (final rating in ratings) {
    processed++;
    if (rating.lastSeen.isBefore(rangeStart) || rating.firstSeen.isAfter(rangeEnd)) {
      continue;
    }
    final events = db.getRatingEventsForSync(rating, after: rangeStart, before: rangeEnd);
    final matches = <String>{};
    final rawDivisions = <String>{};
    final coalesced = <String>{};
    for (final event in events) {
      if (event.date.year != year) {
        continue;
      }
      matches.add(event.matchId);
      final info = await divisionsFor(event.matchId);
      final d = info?.byEntry[event.entryId];
      if (info == null || d == null) {
        missingEntries++;
        continue;
      }
      final tag = info.sportName == targetSport.name ? d : "${info.sportName}:$d";
      rawDivisions.add(tag);
      final mapped = coalesce(info.sportName, d);
      if (mapped == null) {
        unmapped.add(tag);
      }
      coalesced.add(mapped ?? tag);
    }
    if (matches.isEmpty) {
      continue;
    }
    anyInYear++;
    if (matches.length >= minMatches) {
      qualifying.add(_Row(rating, matches, rawDivisions, coalesced));
    }
    if (processed % 500 == 0) {
      console.print("  $processed / ${ratings.length}  (qualifying so far: ${qualifying.length})");
    }
  }

  final loName = uspsaLimitedOptics.name;
  final coName = uspsaCarryOptics.name;

  final loAndCo = qualifying.where((r) => r.coalesced.contains(loName) && r.coalesced.contains(coName)).toList();
  final rawCrossovers = qualifying.where((r) => r.rawDivisions.length >= 2).toList();
  final noDivision = qualifying.where((r) => r.rawDivisions.isEmpty).length;
  final listed = qualifying.where((r) => r.rawDivisions.length >= listMinRaw).toList()
    ..sort((a, b) {
      final c = b.rawDivisions.length.compareTo(a.rawDivisions.length);
      return c != 0 ? c : a.rating.name.compareTo(b.rating.name);
    });

  String setKey(Set<String> s) => s.isEmpty ? "(division not resolved)" : (s.toList()..sort()).join(" + ");
  List<MapEntry<String, int>> tally(Iterable<Set<String>> sets) {
    final counts = <String, int>{};
    for (final s in sets) {
      counts.update(setKey(s), (v) => v + 1, ifAbsent: () => 1);
    }
    return counts.entries.sorted((a, b) => b.value.compareTo(a.value));
  }

  String pct(int n) => qualifying.isEmpty ? "" : " (${(100 * n / qualifying.length).toStringAsFixed(1)}%)";

  final rawCounts = <String, int>{};
  for (final r in qualifying) {
    for (final d in r.rawDivisions) {
      rawCounts.update(d, (v) => v + 1, ifAbsent: () => 1);
    }
  }

  final buf = StringBuffer()
    ..writeln("=== LO/CO division crossover, $year ===")
    ..writeln("Project: $projectName  Group: ${group.name} ($kLoCoGroupUuid)  Sport: ${targetSport.name}")
    ..writeln("Ratings in group: ${ratings.length}")
    ..writeln("≥1 match in $year: $anyInYear")
    ..writeln("≥$minMatches matches in $year: ${qualifying.length}")
    ..writeln("  entered both $loName and $coName (after division maps): ${loAndCo.length}${pct(loAndCo.length)}")
    ..writeln("  entered ≥2 distinct raw division strings: ${rawCrossovers.length}${pct(rawCrossovers.length)}")
    ..writeln("  with no division resolved: $noDivision")
    ..writeln("Matches not found in DB: $missingMatches; events with no matching entry: $missingEntries")
    ..writeln("Raw divisions with no mapping into ${targetSport.name}: "
        "${unmapped.isEmpty ? "none" : (unmapped.toList()..sort()).join(", ")}")
    ..writeln("")
    ..writeln("Raw division strings seen (shooters with ≥$minMatches matches):");
  for (final e in rawCounts.entries.sorted((a, b) => b.value.compareTo(a.value))) {
    buf.writeln("  ${e.value.toString().padLeft(6)}  ${e.key}");
  }
  buf
    ..writeln("")
    ..writeln("By coalesced division set:");
  for (final e in tally(qualifying.map((r) => r.coalesced))) {
    buf.writeln("  ${e.value.toString().padLeft(6)}  ${e.key}");
  }
  buf
    ..writeln("")
    ..writeln("By raw division set:");
  for (final e in tally(qualifying.map((r) => r.rawDivisions))) {
    buf.writeln("  ${e.value.toString().padLeft(6)}  ${e.key}");
  }
  buf
    ..writeln("")
    ..writeln("Shooters with ≥$listMinRaw raw divisions (${listed.length}):");
  if (listed.isEmpty) {
    buf.writeln("  none");
  }
  for (final r in listed) {
    buf.writeln("  ${r.rating.name} (${r.rating.memberNumber}), ${r.matches.length} matches: ${setKey(r.rawDivisions)}");
  }
  console.print(buf.toString());

  if (csvPath.isNotEmpty) {
    final csv = StringBuffer()..writeln("name,memberNumber,matches,rawDivisions,coalescedDivisions,loAndCo");
    for (final r in qualifying.sortedBy((r) => r.rating.name)) {
      final name = r.rating.name.replaceAll('"', "'");
      final both = r.coalesced.contains(loName) && r.coalesced.contains(coName);
      csv.writeln('"$name",${r.rating.memberNumber},${r.matches.length},"${setKey(r.rawDivisions)}","${setKey(r.coalesced)}",$both');
    }
    File(csvPath).writeAsStringSync(csv.toString());
    console.print("Wrote ${qualifying.length} rows to $csvPath");
  }
}
