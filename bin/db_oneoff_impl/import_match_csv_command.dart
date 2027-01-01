/*
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */

/// Import a CSV list of PractiScore matches, and put them in an LLR project.
///
/// Matches are downloaded through the PSv2 source and saved to the database.
/// Matches already in the database are not downloaded again unless refetch is
/// set, or they're recent enough for refetch days. If the project doesn't exist, it is created with default LLR settings
/// and the sport's default rating groups. If it does, matches are added to it,
/// and its settings and groups are left alone.
///
/// Each downloaded match is also uploaded to the SSA server, as the app does. The
/// command won't start unless this machine is allowed to upload. Matches that
/// were already in the database are uploaded if the server doesn't have them.
///
/// A match that fails to download or upload is reported and skipped, so rerunning
/// the command retries only the failures. The exception is a refetched match that
/// fails to upload: the server still has the old version, so it has to be
/// refetched to try again.
///
/// This does not calculate ratings.
///
/// The CSV needs a header row with these columns, in any order. Others are
/// ignored.
/// - PractiScore result ID: the match UUID
/// - Discipline: a sport name, e.g. USPSA. All rows must be the same sport.
/// - Match label, Match date: optional, used for console output
///
/// Launch: dart run bin/db_oneoffs.dart IMC <csvPath> <project> [dry] [refetch|refetch=<days>]
/// Example: dart run bin/db_oneoffs.dart IMC /tmp/Wisconsin-USPSA-2026-Locals.csv "Wisconsin Section LLR" dry
///
/// The exit code is one of the status constants in [ImportMatchCsvCommand].

import "dart:io";

import "package:csv/csv.dart";
import "package:dart_console/dart_console.dart";
import "package:shooting_sports_analyst/closed_sources/psv2/psv2_source.dart";
import "package:shooting_sports_analyst/console/repl.dart";
import "package:shooting_sports_analyst/data/database/analyst_database.dart";
import "package:shooting_sports_analyst/data/database/match/rating_project_database.dart";
import "package:shooting_sports_analyst/data/database/schema/match.dart";
import "package:shooting_sports_analyst/data/database/schema/ratings.dart";
import "package:shooting_sports_analyst/data/ranking/project_settings.dart";
import "package:shooting_sports_analyst/data/ranking/raters/latentlog/latent_log_rater.dart";
import "package:shooting_sports_analyst/data/ranking/raters/latentlog/latent_log_settings.dart";
import "package:shooting_sports_analyst/data/source/match_source_error.dart";
import "package:shooting_sports_analyst/data/source/match_source_registry.dart";
import "package:shooting_sports_analyst/data/source/psc/psc_options.dart";
import "package:shooting_sports_analyst/data/source/ssa_source/ssa_server_source.dart";
import "package:shooting_sports_analyst/data/sport/builtins/registry.dart";
import "package:shooting_sports_analyst/data/sport/model.dart";
import "package:shooting_sports_analyst/flutter_native_providers.dart";
import "package:shooting_sports_analyst/server/providers.dart";
import "package:shooting_sports_analyst/util.dart";

import "base.dart";

const _idColumn = "practiscore result id";
const _sportColumn = "discipline";
const _nameColumn = "match label";
const _dateColumn = "match date";

/// Pause between downloads, to be polite to PractiScore.
const _downloadDelay = Duration(seconds: 5);

/// Give up after this many failed downloads in a row: the problem is probably
/// the token or the network, not the matches.
const _maxConsecutiveFailures = 5;

class ImportMatchCsvCommand extends DbOneoffCommand {
  /// Every match is in the project and on the server.
  static const statusOk = 0;
  /// The command couldn't start or stopped early, or the server is missing
  /// matches that are in the project.
  static const statusFailed = 1;
  /// Some matches couldn't be imported, but the server has every match from the
  /// CSV that is in the project.
  static const statusIncomplete = 2;

  ImportMatchCsvCommand(AnalystDatabase db) : super(db);

  /// The outcome of the last run.
  int status = statusOk;

  @override
  final String key = "IMC";

  @override
  final String title = "Import Match CSV to LLR Project";

  @override
  String? get description =>
      "Download the PractiScore matches listed in a CSV, upload them to the SSA server, and add them to an LLR project.";

  @override
  List<MenuArgument> get arguments => [
    StringMenuArgument(label: "CSV path", description: "Path to the match list", required: true),
    StringMenuArgument(label: "Project", description: "Project to create or add to", required: true),
    BoolMenuArgument(
      label: "Dry run",
      description: "If true, report what would happen without downloading, uploading, or saving",
      required: false,
      defaultValue: false,
    ),
    BoolMenuArgument(
      label: "Refetch",
      description: "If true, download matches that are already in the database",
      required: false,
      defaultValue: false,
    ),
    IntMenuArgument(
      label: "Refetch days",
      description: "Download matches from the last N days even if they're already in the database, to pick up corrections",
      required: false,
      defaultValue: 0,
    ),
  ];

  @override
  Future<void> executor(Console console, List<MenuArgumentValue> arguments) async {
    final csvPath = arguments[0].getAs<String>();
    final projectName = arguments[1].getAs<String>().trim();
    final dryRun = arguments.length > 2 ? arguments[2].getAs<bool>() : false;
    final refetchAll = arguments.length > 3 ? arguments[3].getAs<bool>() : false;
    final refetchDays = arguments.length > 4 ? arguments[4].getAs<int>() : 0;

    // Cleared once we get to the end.
    status = statusFailed;

    final refetchCutoff = DateTime.now().subtract(Duration(days: refetchDays));
    bool shouldRefetch(DbShootingMatch match) => refetchAll || (refetchDays > 0 && match.date.isAfter(refetchCutoff));

    if(projectName.isEmpty) {
      console.print("Project name is required");
      return;
    }

    final file = File(csvPath);
    if(!file.existsSync()) {
      console.print("File does not exist: $csvPath");
      return;
    }

    final List<_CsvMatch> rows;
    final Sport sport;
    try {
      (sport, rows) = _parseCsv(file.readAsStringSync());
    }
    on FormatException catch(e) {
      console.print("Can't read $csvPath: ${e.message}");
      return;
    }

    final existingProject = await db.getRatingProjectByName(projectName);
    if(existingProject != null) {
      if(existingProject.sport != sport) {
        console.print("Project $projectName is a ${existingProject.sportName} project, but the CSV lists ${sport.name} matches");
        return;
      }
      if(existingProject.settings.algorithm is! LatentLogRater) {
        console.print("Project $projectName exists, but is not an LLR project");
        return;
      }
    }

    console.print("${rows.length} ${sport.name} matches in $csvPath");
    console.print(existingProject == null
      ? "Project $projectName will be created"
      : "Project $projectName exists with ${existingProject.matchPointers.length} matches"
    );
    console.print("");

    if(dryRun) {
      await _printDryRun(console, rows, existingProject, shouldRefetch: shouldRefetch);
      status = statusOk;
      return;
    }

    final result = await _importMatches(console, sport, rows, shouldRefetch: shouldRefetch);
    if(result == null) {
      return;
    }
    final (pointers, failures, uploadFailures, aborted) = result;

    console.print("");
    if(pointers.isEmpty) {
      console.print("No matches available, so $projectName was not saved");
    }
    else {
      await _saveProject(console, projectName, sport, existingProject, pointers);
    }

    if(failures.isNotEmpty) {
      console.print("");
      console.print("${failures.length} matches not imported:");
      for(final (row, reason) in failures) {
        console.print("  $row (${row.id}): $reason");
      }
    }
    if(uploadFailures.isNotEmpty) {
      console.print("");
      console.print("${uploadFailures.length} matches in the project, but not uploaded to the SSA server:");
      for(final (row, reason) in uploadFailures) {
        console.print("  $row (${row.id}): $reason");
      }
      console.print("Rerun to try these again, with the same refetch setting if you used one.");
    }
    if(aborted) {
      console.print("");
      console.print("Stopped early. Check the App Check token (token.toml or db/apt.txt), then rerun to pick up the rest.");
    }

    if(!aborted && uploadFailures.isEmpty && pointers.isNotEmpty) {
      status = failures.isEmpty ? statusOk : statusIncomplete;
    }
  }

  (Sport, List<_CsvMatch>) _parseCsv(String contents) {
    final lines = CsvDecoder().convert(contents);
    if(lines.isEmpty) {
      throw FormatException("file is empty");
    }

    final header = lines.first.map((c) => "$c".trim().toLowerCase()).toList();
    final idIndex = header.indexOf(_idColumn);
    final sportIndex = header.indexOf(_sportColumn);
    final nameIndex = header.indexOf(_nameColumn);
    final dateIndex = header.indexOf(_dateColumn);
    if(idIndex < 0 || sportIndex < 0) {
      throw FormatException("header needs 'PractiScore result ID' and 'Discipline' columns");
    }

    Sport? sport;
    final seenIds = <String>{};
    final rows = <_CsvMatch>[];
    for(final (i, line) in lines.indexed.skip(1)) {
      String cell(int index) => index >= 0 && index < line.length ? "${line[index]}".trim() : "";

      if(line.every((c) => "$c".trim().isEmpty)) {
        continue;
      }

      final id = cell(idIndex).toLowerCase();
      if(!uuidRegex.hasMatch(id)) {
        throw FormatException("record ${i + 1} has an invalid match ID '$id'");
      }

      final rowSport = SportRegistry().lookup(cell(sportIndex), caseSensitive: false);
      if(rowSport == null) {
        throw FormatException("record ${i + 1} has an unknown sport '${cell(sportIndex)}'");
      }
      sport ??= rowSport;
      if(rowSport != sport) {
        throw FormatException("record ${i + 1} is ${rowSport.name}, but earlier records are ${sport.name}");
      }

      if(seenIds.add(id)) {
        rows.add(_CsvMatch(id: id, name: cell(nameIndex), date: cell(dateIndex)));
      }
    }

    if(sport == null) {
      throw FormatException("no matches listed");
    }
    return (sport, rows);
  }

  Future<void> _printDryRun(Console console, List<_CsvMatch> rows, DbRatingProject? project, {
    required bool Function(DbShootingMatch) shouldRefetch,
  }) async {
    final projectIds = {...?project?.matchPointers.expand((p) => p.sourceIds)};
    var downloads = 0;
    var additions = 0;
    for(final row in rows) {
      final existing = await db.getMatchBySourceId(row.id);
      final inProject = projectIds.contains(row.id);
      final download = existing == null || shouldRefetch(existing);
      if(download) downloads += 1;
      if(!inProject) additions += 1;
      console.print("${download ? "download" : "use existing"}${inProject ? ", already in project" : ""}: $row");
    }
    console.print("");
    console.print("Dry run: would download $downloads matches and add $additions to the project. Nothing was changed.");
    console.print("A real run also uploads any of these that the SSA server doesn't have.");
  }

  /// Returns null if we can't upload to the SSA server, in which case nothing was
  /// downloaded or changed.
  Future<(List<MatchPointer>, List<(_CsvMatch, String)>, List<(_CsvMatch, String)>, bool)?> _importMatches(
    Console console,
    Sport sport,
    List<_CsvMatch> rows, {
    required bool Function(DbShootingMatch) shouldRefetch,
  }) async {
    final pointers = <MatchPointer>[];
    final failures = <(_CsvMatch, String)>[];
    final uploadFailures = <(_CsvMatch, String)>[];
    var consecutiveFailures = 0;
    var aborted = false;
    PSv2MatchSource? source;

    // In debug mode, PSv2MatchSource uploads each match it fetches to the SSA
    // server, but only logs failures. Turn that off, and upload here instead so
    // that failures can be reported.
    final previousDebugProvider = FlutterOrNative.debugModeProvider;
    FlutterOrNative.debugModeProvider = ServerDebugProvider(isMultiIsolate: false, isDebugMode: false);
    try {
      final (uploadTarget, prepareError) = await _prepareUpload();
      if(uploadTarget == null) {
        console.print("Can't upload to the SSA server, so nothing was downloaded: $prepareError");
        return null;
      }

      for(final (i, row) in rows.indexed) {
        final progress = "[${i + 1}/${rows.length}]";

        final existing = await db.getMatchBySourceId(row.id);
        if(existing != null && existing.sportName != sport.name) {
          failures.add((row, "already in the database as a ${existing.sportName} match"));
          console.print("$progress FAILED $row: ${failures.last.$2}");
          continue;
        }

        // Matches we already have go in the project even if we stopped early, or
        // if refetching them fails.
        if(existing != null) {
          pointers.add(MatchPointer.fromDbMatch(existing));
        }

        if(existing != null && (aborted || !shouldRefetch(existing))) {
          final (uploaded, uploadError) = await _uploadIfMissing(uploadTarget, row, existing);
          if(uploadError != null) {
            uploadFailures.add((row, uploadError));
          }
          console.print("$progress already in database${uploaded ? ", uploaded" : ""}${uploadError != null ? ", UPLOAD FAILED" : ""}: $row");
          continue;
        }

        if(aborted) {
          failures.add((row, "not attempted"));
          continue;
        }

        if(source == null) {
          source = PSv2MatchSource();
        }
        else {
          await Future.delayed(_downloadDelay);
        }

        String? failure;
        final (match, error) = await _download(source, row, sport);
        if(match == null) {
          failure = error!.reason;
          consecutiveFailures += 1;
          aborted = error.unauthorized || consecutiveFailures >= _maxConsecutiveFailures;
        }
        else {
          consecutiveFailures = 0;
          if(match.shooters.isEmpty) {
            failure = "no competitors in the results";
          }
          else {
            final saved = await db.saveMatch(match);
            if(saved.isErr()) {
              failure = "couldn't save: ${saved.unwrapErr().message}";
            }
            else if(existing == null) {
              pointers.add(MatchPointer.fromDbMatch(saved.unwrap()));
            }
          }
        }

        if(match == null || failure != null) {
          failures.add((row, "$failure${existing != null ? " (keeping the version in the database)" : ""}"));
          console.print("$progress FAILED $row: ${failures.last.$2}");
          if(existing != null) {
            final (_, uploadError) = await _uploadIfMissing(uploadTarget, row, existing);
            if(uploadError != null) {
              uploadFailures.add((row, uploadError));
            }
          }
          continue;
        }

        final uploadError = await _upload(uploadTarget, match);
        if(uploadError != null) {
          uploadFailures.add((row, uploadError));
        }
        console.print("$progress downloaded${uploadError == null ? " and uploaded" : ", UPLOAD FAILED"}: "
          "${match.name}, ${match.shooters.length} competitors, ${match.stages.length} stages");
      }
    }
    finally {
      FlutterOrNative.debugModeProvider = previousDebugProvider;
    }

    return (pointers, failures, uploadFailures, aborted);
  }

  Future<(ShootingMatch?, _DownloadError?)> _download(PSv2MatchSource source, _CsvMatch row, Sport sport) async {
    try {
      final result = await source.getMatchFromId(
        row.id,
        sport: sport,
        options: PscMatchFetchOptions(
          ignoreUnknownDivisions: true,
          fuzzyHitFactorDivisionMatching: true,
        ),
      );
      if(result.isOk()) {
        return (result.unwrap(), null);
      }

      final error = result.unwrapErr();
      if(error is NetworkErrorWithResponse) {
        // The full message includes the response body, which can be a whole web page.
        final status = error.response.statusCode;
        return (null, _DownloadError("HTTP $status", unauthorized: status == 401 || status == 403));
      }
      return (null, _DownloadError(error.message));
    }
    catch(e) {
      return (null, _DownloadError("$e"));
    }
  }

  /// Get the SSA server source, or the reason we can't upload to it.
  Future<(SSAServerMatchSource?, String?)> _prepareUpload() async {
    try {
      final source = MatchSourceRegistry().getByCodeOrNull(SSAServerMatchSource.ssaServerCode);
      if(source is! SSAServerMatchSource) {
        return (null, "SSA server source is unavailable");
      }
      if(!await source.authenticatedCanUpload()) {
        return (null, "couldn't sign in with an upload role. The server may be down, or the ssaServer settings in config.toml may be wrong");
      }
      return (source, null);
    }
    catch(e) {
      return (null, "$e");
    }
  }

  /// Upload a match from the database if the SSA server doesn't have it. Returns
  /// whether it was uploaded, and the reason if the check or upload failed.
  Future<(bool, String?)> _uploadIfMissing(SSAServerMatchSource target, _CsvMatch row, DbShootingMatch dbMatch) async {
    try {
      if(!await target.authenticatedCanUpload()) {
        return (false, "not signed in with an upload role");
      }
      final hasMatch = await target.hasMatch(row.id);
      if(hasMatch.isErr()) {
        final error = hasMatch.unwrapErr();
        return (false, "couldn't check the server: "
          "${error is NetworkErrorWithResponse ? "HTTP ${error.response.statusCode}" : error.message}");
      }
      if(hasMatch.unwrap()) {
        return (false, null);
      }
      final match = await dbMatch.hydrate();
      if(match.isErr()) {
        return (false, "couldn't read the match from the database: ${match.unwrapErr().message}");
      }
      final error = await _upload(target, match.unwrap());
      return (error == null, error);
    }
    catch(e) {
      return (false, "$e");
    }
  }

  /// Upload a match to the SSA server, returning the reason if it fails.
  Future<String?> _upload(SSAServerMatchSource target, ShootingMatch match) async {
    try {
      // Reauthenticates if the session expired during the import.
      if(!await target.authenticatedCanUpload()) {
        return "not signed in with an upload role";
      }
      final error = await target.uploadMatch(match);
      if(error is NetworkErrorWithResponse) {
        return "HTTP ${error.response.statusCode}";
      }
      return error?.message;
    }
    catch(e) {
      return "$e";
    }
  }

  Future<void> _saveProject(
    Console console,
    String name,
    Sport sport,
    DbRatingProject? existingProject,
    List<MatchPointer> pointers,
  ) async {
    final DbRatingProject project;
    if(existingProject != null) {
      project = existingProject;
    }
    else {
      project = DbRatingProject(
        sportName: sport.name,
        name: name,
        settings: RatingProjectSettings(
          algorithm: LatentLogRater(settings: LatentLogSettings()),
        ),
      );
      project.groups = sport.builtinRatingGroupsProvider?.defaultRatingGroups ?? [];
    }

    // Compare by source ID alone. MatchPointer equality includes the source
    // code, so it misses the same match from two sources.
    final projectIds = {...project.matchPointers.expand((p) => p.sourceIds)};
    final newPointers = [
      for(final pointer in pointers)
        if(!pointer.sourceIds.any(projectIds.contains)) pointer,
    ];
    project.matchPointers = [...project.matchPointers, ...newPointers];
    await db.saveRatingProject(project);

    console.print("${existingProject == null ? "Created" : "Updated"} project ${project.name}: "
      "added ${newPointers.length} matches, ${project.matchPointers.length} total");
    if(project.filteredMatchPointers.isNotEmpty) {
      console.print("This project has a match filter, so ratings will ignore the new matches until the filter is updated");
    }
  }
}

class _CsvMatch {
  final String id;
  final String name;
  final String date;

  _CsvMatch({required this.id, required this.name, required this.date});

  @override
  String toString() => [date, name.isEmpty ? id : name].where((s) => s.isNotEmpty).join(" ");
}

class _DownloadError {
  final String reason;
  final bool unauthorized;

  _DownloadError(this.reason, {this.unauthorized = false});
}
