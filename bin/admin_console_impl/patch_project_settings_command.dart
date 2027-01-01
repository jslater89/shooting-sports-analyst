import "dart:convert";

import "package:dart_console/dart_console.dart";
import "package:shooting_sports_analyst/console/repl.dart";
import "package:shooting_sports_analyst/data/database/match/rating_project_database.dart";
import "package:shooting_sports_analyst/data/database/schema/ratings.dart";

import "base.dart";
import "calculate_rating_project_command.dart";

/// Patch keys in a rating project's encoded settings in place, then
/// optionally run a full recalculation. Used for headless backtest sweeps.
///
/// CLI: dart run bin/admin_console.dart PPS "<project name>" [key=value ...]
///        [--show] [--no-calc] [--skip-dedup]
///
/// Values parse as int, then double, then true/false, else string. Keys are
/// the raw JSON keys in encodedSettings (e.g. latentLogStartingDispersion).
/// With no key=value pairs and --show, prints the settings and exits.
class PatchProjectSettingsCommand extends AdminConsoleCommand {
  PatchProjectSettingsCommand(super.ctx);

  @override
  final String key = "PPS";

  @override
  final String title = "Patch Project Settings";

  @override
  List<MenuArgument> get arguments => const [];

  @override
  Future<void> executor(Console console, List<MenuArgumentValue> arguments) async {
    console.print("Use CLI: dart run bin/admin_console.dart PPS \"<project>\" key=value ... [--show] [--no-calc]");
  }

  Future<bool> run(Console console, List<String> args) async {
    if(args.isEmpty) {
      console.print("Usage: PPS \"<project>\" [key=value ...] [--show] [--no-calc] [--skip-dedup]");
      return false;
    }
    final name = args.first;
    if(name == "--list") {
      for(final p in await ctx.db.getAllRatingProjects()) {
        console.print("  ${p.id}: ${p.name} (${p.matchesToUse().length} matches, full=${p.completedFullCalculation})");
      }
      return true;
    }
    bool show = false;
    bool calc = true;
    bool skipDedup = false;
    String? grep;
    String? createFrom;
    DateTime? before;
    final patches = <String, dynamic>{};
    for(final a in args.skip(1)) {
      if(a == "--show") {
        show = true;
      }
      else if(a == "--no-calc") {
        calc = false;
      }
      else if(a == "--skip-dedup") {
        skipDedup = true;
      }
      else if(a.startsWith("--grep=")) {
        grep = a.substring(7).toLowerCase();
      }
      else if(a.startsWith("--create-from=")) {
        createFrom = a.substring(14);
      }
      else if(a.startsWith("--before=")) {
        before = DateTime.parse(a.substring(9));
      }
      else if(a.contains("=")) {
        final idx = a.indexOf("=");
        patches[a.substring(0, idx)] = _parse(a.substring(idx + 1));
      }
      else {
        console.print("Unrecognized argument: $a");
        return false;
      }
    }

    if(createFrom != null) {
      // Clone settings, groups, mappings and (optionally date-cut) match list
      // from another project into a new project named [name].
      if(await ctx.db.getRatingProjectByName(name) != null) {
        console.print("Refusing to create: $name already exists");
        return false;
      }
      final src = await ctx.db.getRatingProjectByName(createFrom);
      if(src == null) {
        console.print("Source project not found: $createFrom");
        return false;
      }
      final json = src.toJson();
      json["name"] = name;
      bool keep(dynamic m) {
        if(before == null) return true;
        final d = DateTime.parse((m as Map<String, dynamic>)["date"] as String);
        return d.isBefore(before);
      }
      for(final k in ["matchPointers", "filteredMatchPointers", "matchInProgressPointers"]) {
        json[k] = (json[k] as List<dynamic>).where(keep).toList();
      }
      final created = DbRatingProject.fromJson(json);
      await ctx.db.saveRatingProject(created, checkName: true);
      console.print("Created $name (id ${created.id}) from $createFrom with "
          "${created.matchesToUse().length} of ${src.matchesToUse().length} matches"
          "${before == null ? "" : " before $before"}");
    }

    DbRatingProject? project = await ctx.db.getRatingProjectByName(name);
    if(project == null) {
      console.print("Project not found: $name");
      return false;
    }

    final settings = project.jsonDecodedSettings;
    if(patches.isNotEmpty) {
      for(final e in patches.entries) {
        if(!settings.containsKey(e.key)) {
          console.print("Refusing to add unknown key ${e.key} (not present in encoded settings)");
          return false;
        }
        var value = e.value;
        if(settings[e.key] is double && value is int) {
          value = value.toDouble();
        }
        console.print("  ${e.key}: ${settings[e.key]} -> $value");
        settings[e.key] = value;
      }
      project.encodedSettings = jsonEncode(settings);
      await ctx.db.saveRatingProject(project, checkName: true, saveLinks: false);
      project = await ctx.db.getRatingProjectById(project.id);
      if(project == null) {
        console.print("Project vanished after save");
        return false;
      }
    }

    if(show) {
      final current = project.jsonDecodedSettings;
      final keys = current.keys.toList()..sort();
      for(final k in keys) {
        final v = current[k].toString(); console.print("  $k = ${v.length > 200 ? "${v.substring(0, 200)}... (${v.length} chars)" : v}");
      }
      final matches = project.matchesToUse();
      final dates = matches.map((m) => m.date).nonNulls.toList()..sort();
      console.print("  matchesToUse: ${matches.length}"
          "${dates.isEmpty ? "" : " from ${dates.first} to ${dates.last}"}");
      console.print("  completedFullCalculation: ${project.completedFullCalculation}");
    }
    if(grep != null) {
      final g = grep;
      final hits = project.matchesToUse().where((m) => m.name.toLowerCase().contains(g)).toList()
        ..sort((a, b) => a.date!.compareTo(b.date!));
      for(final m in hits) {
        console.print("  ${m.date?.toIso8601String().substring(0, 10)}  ${m.name}  ${m.sourceIds}");
      }
      if(patches.isEmpty) {
        return true;
      }
    }

    if(!calc || (patches.isEmpty && show)) {
      return true;
    }

    return CalculateRatingProjectCommand(ctx).calculateProject(
      console,
      project,
      fullRecalc: true,
      skipDeduplication: skipDedup,
    );
  }

  static dynamic _parse(String v) {
    final i = int.tryParse(v);
    if(i != null) return i;
    final d = double.tryParse(v);
    if(d != null) return d;
    if(v == "true") return true;
    if(v == "false") return false;
    return v;
  }
}
