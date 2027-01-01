// ignore_for_file: unused_local_variable, unused_element
// ignore_for_file: unused_import

/*
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */


import 'dart:io';
import 'dart:math';

import 'package:collection/collection.dart';
import 'package:dart_console/dart_console.dart';
import 'package:data/stats.dart' show WeibullDistribution;
import 'package:isar_community/isar.dart';
import 'package:shooting_sports_analyst/closed_sources/ssa_auth_client/dart_machine_fingerprinter.dart';
import 'package:shooting_sports_analyst/config/serialized_config.dart';
import 'package:shooting_sports_analyst/console/labeled_progress_bar.dart';
import 'package:shooting_sports_analyst/console/repl.dart';
import 'package:shooting_sports_analyst/data/database/analyst_database.dart';
import 'package:shooting_sports_analyst/data/database/match/hydrated_cache.dart';
import 'package:shooting_sports_analyst/data/database/match/rating_project_database.dart';
import 'package:shooting_sports_analyst/data/database/schema/match.dart';
import 'package:shooting_sports_analyst/data/database/schema/match_heat.dart';
import 'package:shooting_sports_analyst/data/database/schema/ratings.dart';
import 'package:shooting_sports_analyst/data/math/distribution_tools.dart';
import 'package:shooting_sports_analyst/data/ranking/model/shooter_rating.dart';
import 'package:shooting_sports_analyst/data/ranking/raters/elo/elo_shooter_rating.dart';
import 'package:shooting_sports_analyst/data/ranking/scaling/rating_scaler.dart';
import 'package:shooting_sports_analyst/data/ranking/scaling/standardized_maximum_scaler.dart';
import 'package:shooting_sports_analyst/data/source/classifiers/classifier_import.dart';
import 'package:shooting_sports_analyst/data/source/classifiers/icore_export_converter.dart';
import 'package:shooting_sports_analyst/data/sport/builtins/icore.dart';
import 'package:shooting_sports_analyst/data/sport/builtins/uspsa.dart';
import 'package:shooting_sports_analyst/data/sport/model.dart';
import 'package:shooting_sports_analyst/data/sport/shooter/filter_set.dart';
import 'package:shooting_sports_analyst/flutter_native_providers.dart';
import 'package:shooting_sports_analyst/logger.dart';
import 'package:shooting_sports_analyst/server/providers.dart';
import 'package:shooting_sports_analyst/util.dart';
import 'package:shooting_sports_analyst/version.dart';

import 'db_oneoff_impl/check_location_proportion.dart';
import 'db_oneoff_impl/glicko2_rating_gap_command.dart';
import 'db_oneoff_impl/prediction_percentages.dart';
import 'db_oneoff_impl/predictions_to_odds.dart';
import 'db_oneoff_impl/stacked_labeled_progress_bar_test.dart';
import 'db_oneoff_impl/stage_counts_by_year_command.dart';
import 'server.dart';
import 'db_oneoff_impl/base.dart';
import 'db_oneoff_impl/tom_castro_command.dart';
import 'db_oneoff_impl/match_bump_gms_command.dart';
import 'db_oneoff_impl/does_my_query_work_command.dart';
import 'db_oneoff_impl/lady_90_percent_finishes_command.dart';
import 'db_oneoff_impl/analyze_icore_dump_command.dart';
import 'db_oneoff_impl/import_icore_dump_command.dart';
import 'db_oneoff_impl/winning_points_by_date_command.dart';
import 'db_oneoff_impl/stage_size_analysis_command.dart';
import 'db_oneoff_impl/elo_inflation_analysis.dart';
import 'db_oneoff_impl/speed_accuracy_bifecta.dart';
import 'db_oneoff_impl/ties.dart';
import 'db_oneoff_impl/find_miff_test_matches_command.dart';
import 'db_oneoff_impl/import_match_command.dart';
import 'db_oneoff_impl/state_shooters_command.dart';
import 'db_oneoff_impl/export_miffs_command.dart';
import 'db_oneoff_impl/import_miffs_command.dart';
import 'db_oneoff_impl/set_match_date_command.dart';
import 'db_oneoff_impl/finding_adrian_randle.dart';
import 'db_oneoff_impl/lady_rating_analysis_command.dart';
import 'db_oneoff_impl/fix_future_match_sport_names_command.dart';
import 'db_oneoff_impl/open_style_analysis_command.dart';
import 'db_oneoff_impl/major_entry_counts_command.dart';
import 'db_oneoff_impl/generate_invitational_invites.dart';
import 'db_oneoff_impl/long_shot_place_command.dart';
import 'db_oneoff_impl/r_start_prior_command.dart';
import 'db_oneoff_impl/backtest_raters_command.dart';
import 'db_oneoff_impl/top_rated_finish_spread_command.dart';
import "db_oneoff_impl/rating_demographics_by_class_command.dart";
import "db_oneoff_impl/area_match_research_command.dart";
import "db_oneoff_impl/career_field_adjusted_metrics_command.dart";
import "db_oneoff_impl/co_lo_nationals_overlap_command.dart";
import "db_oneoff_impl/division_handicap_command.dart";
import "db_oneoff_impl/division_link_bridge_command.dart";
import "db_oneoff_impl/distinguished_grandmaster_command.dart";
import "db_oneoff_impl/finish_streaks_command.dart";
import "db_oneoff_impl/rating_project_correspondence_command.dart";
import "db_oneoff_impl/loco_correspondence_command.dart";
import "db_oneoff_impl/elite_head_to_head_command.dart";
import "db_oneoff_impl/shot_both_years_command.dart";
import "db_oneoff_impl/loco_crossover_command.dart";
import "db_oneoff_impl/scoring_close_flips_command.dart";
import "db_oneoff_impl/match_slope_command.dart";
import "db_oneoff_impl/distinct_area_champions_command.dart";
import "db_oneoff_impl/tight_podium_span_command.dart";
import "db_oneoff_impl/closest_match_finish_command.dart";
import "db_oneoff_impl/weekend_double_ratings_command.dart";
import "db_oneoff_impl/bomb_fail_to_finish_command.dart";
import "db_oneoff_impl/most_stages_in_month_command.dart";
import "db_oneoff_impl/nationals_points_champion_command.dart";
import "db_oneoff_impl/match_heat_debug_command.dart";
import "db_oneoff_impl/stage_reference_hit_factor_command.dart";
import "db_oneoff_impl/season_tier_command.dart";
import "db_oneoff_impl/co_lo_gdp_command.dart";
import "db_oneoff_impl/llr_rho_estimate_command.dart";
import "db_oneoff_impl/llr_rho_pairs_command.dart";
import "db_oneoff_impl/llr_noise_model_command.dart";
import "db_oneoff_impl/florida_triple_crown_command.dart";
import "db_oneoff_impl/icore_classifier_gm_command.dart";
import "db_oneoff_impl/year_group_counts_command.dart";
import "db_oneoff_impl/road_warrior_command.dart";
import "db_oneoff_impl/import_match_csv_command.dart";

late SSALogger _log = SSALogger("DbOneoffs");

Future<void> main(List<String> args) async {
  FlutterOrNative.debugModeProvider = ServerDebugProvider();
  FlutterOrNative.isolateModeProvider = ServerDebugProvider(isMultiIsolate: false);
  SSALogger.consoleOutput = false;
  SSALogger.fileOutput = true;
  await _log.ready;

  await ConfigLoader().readyFuture;
  var config = ConfigLoader().config;
  FlutterOrNative.configProvider = ServerConfigProvider(config);
  FlutterOrNative.machineFingerprintProvider = DartOnlyMachineFingerprinter();

  var db = await AnalystDatabase();
  await db.ready;

  var console = Console();

  if(args.length > 0) {
    var command = args[0];
    if(command == "IM") {
      var sport = args[1];
      var file = args[2];
      await ImportMatchCommand(db).executor(console, [
        MenuArgumentValue<String>(argument: StringMenuArgument(label: "sport"), value: sport),
        MenuArgumentValue<String>(argument: StringMenuArgument(label: "file"), value: file),
      ]);
    }
    else if(command == "IMC") {
      final flags = args.skip(3).map((a) => a.toLowerCase()).toSet();
      const refetchDaysPrefix = "refetch=";
      final refetchDaysFlag = flags.where((f) => f.startsWith(refetchDaysPrefix)).firstOrNull;
      final refetchDays = refetchDaysFlag == null ? 0 : int.tryParse(refetchDaysFlag.substring(refetchDaysPrefix.length));
      if(args.length < 3 || refetchDays == null || refetchDays < 0 || flags.difference({"dry", "refetch", refetchDaysFlag}).isNotEmpty) {
        exitCode = ImportMatchCsvCommand.statusFailed;
        console.print("Usage: IMC <csvPath> <projectName> [dry] [refetch|refetch=<days>]");
        console.print("Example: IMC /tmp/Wisconsin-USPSA-2026-Locals.csv \"Wisconsin Section LLR\" dry");
        return;
      }
      final imcCmd = ImportMatchCsvCommand(db);
      final defs = imcCmd.arguments;
      await imcCmd.executor(console, [
        MenuArgumentValue<String>(argument: defs[0] as StringMenuArgument, value: args[1]),
        MenuArgumentValue<String>(argument: defs[1] as StringMenuArgument, value: args[2]),
        MenuArgumentValue<bool>(argument: defs[2] as BoolMenuArgument, value: flags.contains("dry")),
        MenuArgumentValue<bool>(argument: defs[3] as BoolMenuArgument, value: flags.contains("refetch")),
        MenuArgumentValue<int>(argument: defs[4] as IntMenuArgument, value: refetchDays),
      ]);
      exitCode = imcCmd.status;
    }
    else if(command == "CLP") {
      await CheckLocationProportionCommand(db).executor(console, []);
    }
    else if(command == "EM") {
      var directory = args[1];
      await ExportMiffsCommand(db).executor(console, [
        MenuArgumentValue<String>(argument: StringMenuArgument(label: "directory"), value: directory),
      ]);
    }
    else if(command == "GI") {
      if(args.length < 2) {
        console.print("Usage: GI <config-path>");
        return;
      }
      var configPath = args[1];
      await GenerateInvitationalInvitesCommand(db).executor(
        console,
        [
          MenuArgumentValue<String>(
            argument: StringMenuArgument(label: "Config path"),
            value: configPath,
          ),
        ],
      );
    }
    else if(command == "BR") {
      await BacktestRatersCommand(db).executor(console, []);
    }
    else if(command == "SBY") {
      await ShotBothYearsCommand(db).executor(console, []);
    }
    else if(command == "LCX") {
      // Positional args follow the LCX menu order; omitted ones use defaults.
      final lcxCmd = LocoCrossoverCommand(db);
      final values = <MenuArgumentValue>[];
      for(var (i, def) in lcxCmd.arguments.indexed) {
        if(args.length <= i + 1) break;
        if(def is IntMenuArgument) {
          values.add(MenuArgumentValue<int>(argument: def, value: int.tryParse(args[i + 1]) ?? def.getDefault()!));
        }
        else if(def is StringMenuArgument) {
          values.add(MenuArgumentValue<String>(argument: def, value: args[i + 1]));
        }
      }
      await lcxCmd.executor(console, values);
    }
    else if(command == "MJR") {
      // Positional args follow the MJR menu order (year, entries, project, list size); omitted ones use defaults.
      final mjrCmd = MajorEntryCountsCommand(db);
      final values = <MenuArgumentValue>[];
      for(var (i, def) in mjrCmd.arguments.indexed) {
        if(args.length <= i + 1) break;
        if(def is IntMenuArgument) {
          values.add(MenuArgumentValue<int>(argument: def, value: int.tryParse(args[i + 1]) ?? def.getDefault()!));
        }
        else if(def is StringMenuArgument) {
          values.add(MenuArgumentValue<String>(argument: def, value: args[i + 1]));
        }
      }
      await mjrCmd.executor(console, values);
    }
    else if(command == "AMR") {
      if(args.length < 3) {
        console.print("Usage: AMR <year> <finishRatio>");
        console.print("Example: AMR 2024 0.8   # year 2024, min 80% of winner score");
        return;
      }
      final year = int.tryParse(args[1]);
      final ratioStr = args[2];
      if(year == null) {
        console.print("Invalid year: ${args[1]}");
        return;
      }
      await AreaMatchResearchCommand(db).executor(
        console,
        [
          MenuArgumentValue<int>(argument: IntMenuArgument(label: "Year", required: true), value: year),
          MenuArgumentValue<String>(
            argument: StringMenuArgument(label: "Finish ratio", required: true),
            value: ratioStr,
          ),
        ],
      );
    }
    else if (command == "CFA") {
      final careerCmd = CareerFieldAdjustedMetricsCommand(db);
      final defs = careerCmd.arguments;
      final str0 = defs[0] as StringMenuArgument;
      final int0 = defs[1] as IntMenuArgument;
      final int1 = defs[2] as IntMenuArgument;
      final int2 = defs[3] as IntMenuArgument;
      final int3 = defs[4] as IntMenuArgument;
      final strCompare = defs[5] as StringMenuArgument;
      final strCsv = defs[6] as StringMenuArgument;
      final strTraj = defs[7] as StringMenuArgument;
      if (args.length == 1) {
        console.print(
          "Usage: CFA [projectName] [durationYears] [minMatches] [minYearsTrajectory] [minDataYear] [compareProject] [csvPath] [trajectoryCsvPath]",
        );
        console.print("Example: CFA \"L2s Main LLR\" 3 8 4 2018 \"\" \"\" /tmp/co_trajectories.csv");
        console.print("Omit trailing args to use defaults from ${careerCmd.key} menu definitions.");
      }
      int pickInt(int argIndex, IntMenuArgument spec) {
        if (args.length <= argIndex) {
          return spec.getDefault()!;
        }
        return int.tryParse(args[argIndex]) ?? spec.getDefault()!;
      }

      final projectName = args.length > 1 ? args[1] : str0.getDefault()!;
      final durationYears = pickInt(2, int0);
      final minMatches = pickInt(3, int1);
      final minYearsTrajectory = pickInt(4, int2);
      final minDataYear = pickInt(5, int3);
      final compareProject = args.length > 6 ? args[6] : (strCompare.getDefault() ?? "");
      final csvPath = args.length > 7 ? args[7] : (strCsv.getDefault() ?? "");
      final trajectoryCsv = args.length > 8 ? args[8] : (strTraj.getDefault() ?? "");
      await careerCmd.executor(
        console,
        [
          MenuArgumentValue<String>(argument: str0, value: projectName),
          MenuArgumentValue<int>(argument: int0, value: durationYears),
          MenuArgumentValue<int>(argument: int1, value: minMatches),
          MenuArgumentValue<int>(argument: int2, value: minYearsTrajectory),
          MenuArgumentValue<int>(argument: int3, value: minDataYear),
          MenuArgumentValue<String>(argument: strCompare, value: compareProject),
          MenuArgumentValue<String>(argument: strCsv, value: csvPath),
          MenuArgumentValue<String>(argument: strTraj, value: trajectoryCsv),
        ],
      );
    }
    else if(command == "SRH") {
      final srhCmd = StageReferenceHitFactorCommand(db);
      final defs = srhCmd.arguments;
      final startArg = defs[0] as IntMenuArgument;
      final endArg = defs[1] as IntMenuArgument;
      final projectArg = defs[2] as StringMenuArgument;
      final groupArg = defs[3] as StringMenuArgument;
      final lowArg = defs[4] as StringMenuArgument;
      final highArg = defs[5] as StringMenuArgument;
      final momentumArg = defs[6] as StringMenuArgument;
      final sdArg = defs[7] as StringMenuArgument;
      final priorArg = defs[8] as IntMenuArgument;
      final minNArg = defs[9] as IntMenuArgument;
      final csvArg = defs[10] as StringMenuArgument;

      int pickInt(int index, IntMenuArgument spec) {
        if(args.length <= index) {
          return spec.getDefault()!;
        }
        return int.tryParse(args[index]) ?? spec.getDefault()!;
      }

      String pickString(int index, StringMenuArgument spec) {
        if(args.length <= index) {
          return spec.getDefault() ?? "";
        }
        return args[index];
      }

      await srhCmd.executor(
        console,
        [
          MenuArgumentValue<int>(argument: startArg, value: pickInt(1, startArg)),
          MenuArgumentValue<int>(argument: endArg, value: pickInt(2, endArg)),
          MenuArgumentValue<String>(argument: projectArg, value: pickString(3, projectArg)),
          MenuArgumentValue<String>(argument: groupArg, value: pickString(4, groupArg)),
          MenuArgumentValue<String>(argument: lowArg, value: pickString(5, lowArg)),
          MenuArgumentValue<String>(argument: highArg, value: pickString(6, highArg)),
          MenuArgumentValue<String>(argument: momentumArg, value: pickString(7, momentumArg)),
          MenuArgumentValue<String>(argument: sdArg, value: pickString(8, sdArg)),
          MenuArgumentValue<int>(argument: priorArg, value: pickInt(9, priorArg)),
          MenuArgumentValue<int>(argument: minNArg, value: pickInt(10, minNArg)),
          MenuArgumentValue<String>(argument: csvArg, value: pickString(11, csvArg)),
        ],
      );
    }
    else if(command == "SLP") {
      if(args.length < 3) {
        console.print("Usage: SLP <startYear> <endYear> [projectName] [matchSearch] [minN]");
        console.print("Example: SLP 2024 2026   # matches from 2024 through 2026");
        return;
      }
      final startYear = int.tryParse(args[1]);
      final endYear = int.tryParse(args[2]);
      if(startYear == null) {
        console.print("Invalid start year: ${args[1]}");
        return;
      }
      if(endYear == null) {
        console.print("Invalid end year: ${args[2]}");
        return;
      }
      final slopeCmd = MatchSlopeCommand(db);
      final defs = slopeCmd.arguments;
      final startArg = defs[0] as IntMenuArgument;
      final endArg = defs[1] as IntMenuArgument;
      final projectArg = defs[2] as StringMenuArgument;
      final searchArg = defs[3] as StringMenuArgument;
      final minNArg = defs[4] as IntMenuArgument;
      final projectName = args.length > 3 ? args[3] : (projectArg.getDefault() ?? "");
      final matchSearch = args.length > 4 ? args[4] : (searchArg.getDefault() ?? "");
      final minN = args.length > 5
          ? (int.tryParse(args[5]) ?? minNArg.getDefault()!)
          : minNArg.getDefault()!;
      await slopeCmd.executor(
        console,
        [
          MenuArgumentValue<int>(argument: startArg, value: startYear),
          MenuArgumentValue<int>(argument: endArg, value: endYear),
          MenuArgumentValue<String>(argument: projectArg, value: projectName),
          MenuArgumentValue<String>(argument: searchArg, value: matchSearch),
          MenuArgumentValue<int>(argument: minNArg, value: minN),
        ],
      );
    }
    else if(command == "IID") {
      var file = args[1];
      await ImportIcoreDumpCommand(db).executor(console, [
        MenuArgumentValue<String>(argument: StringMenuArgument(label: "file"), value: file),
      ]);
    }
    else if(command == "DLB") {
      // Positional args follow the DLB menu order; omitted ones use defaults.
      final dlbCmd = DivisionLinkBridgeCommand(db);
      final values = <MenuArgumentValue>[];
      for(var (i, def) in dlbCmd.arguments.indexed) {
        if(args.length <= i + 1) break;
        if(def is IntMenuArgument) {
          values.add(MenuArgumentValue<int>(argument: def, value: int.tryParse(args[i + 1]) ?? def.getDefault()!));
        }
        else if(def is StringMenuArgument) {
          values.add(MenuArgumentValue<String>(argument: def, value: args[i + 1]));
        }
      }
      await dlbCmd.executor(console, values);
    }
    else if(command == "DAC") {
      await DistinctAreaChampionsCommand(db).executor(console, []);
    }
    else if(command == "NPC") {
      await NationalsPointsChampionCommand(db).executor(console, []);
    }
    else if(command == "WKD") {
      final wkdCmd = WeekendDoubleRatingsCommand(db);
      final defs = wkdCmd.arguments;
      final projectArg = defs[0] as StringMenuArgument;
      final pctArg = defs[1] as StringMenuArgument;
      final projectName = args.length > 1 ? args[1] : (projectArg.getDefault() ?? "");
      final percentile = args.length > 2 ? args[2] : (pctArg.getDefault() ?? "75");
      await wkdCmd.executor(
        console,
        [
          MenuArgumentValue<String>(argument: projectArg, value: projectName),
          MenuArgumentValue<String>(argument: pctArg, value: percentile),
        ],
      );
    }
    else if(command == "BF") {
      if(args.length < 3) {
        console.print("Usage: BF <startYear> <endYear> [projectName]");
        console.print("Example: BF 2022 2026");
        return;
      }
      final startYear = int.tryParse(args[1]);
      final endYear = int.tryParse(args[2]);
      if(startYear == null) {
        console.print("Invalid start year: ${args[1]}");
        return;
      }
      if(endYear == null) {
        console.print("Invalid end year: ${args[2]}");
        return;
      }
      final bfCmd = BombFailToFinishCommand(db);
      final defs = bfCmd.arguments;
      final startArg = defs[0] as IntMenuArgument;
      final endArg = defs[1] as IntMenuArgument;
      final projectArg = defs[2] as StringMenuArgument;
      final bombArg = defs[3] as StringMenuArgument;
      final minArg = defs[4] as IntMenuArgument;
      final minMatchesArg = defs[5] as IntMenuArgument;
      final projectName = args.length > 3 ? args[3] : (projectArg.getDefault() ?? "");
      await bfCmd.executor(
        console,
        [
          MenuArgumentValue<int>(argument: startArg, value: startYear),
          MenuArgumentValue<int>(argument: endArg, value: endYear),
          MenuArgumentValue<String>(argument: projectArg, value: projectName),
          MenuArgumentValue<String>(argument: bombArg, value: bombArg.getDefault()!),
          MenuArgumentValue<int>(argument: minArg, value: minArg.getDefault()!),
          MenuArgumentValue<int>(argument: minMatchesArg, value: minMatchesArg.getDefault()!),
        ],
      );
    }
    else if(command == "MSM") {
      final msmCmd = MostStagesInMonthCommand(db);
      final defs = msmCmd.arguments;
      final projectArg = defs[0] as StringMenuArgument;
      final topArg = defs[1] as IntMenuArgument;
      final projectName = args.length > 1 ? args[1] : (projectArg.getDefault() ?? "");
      final topN = args.length > 2
          ? (int.tryParse(args[2]) ?? topArg.getDefault()!)
          : topArg.getDefault()!;
      await msmCmd.executor(
        console,
        [
          MenuArgumentValue<String>(argument: projectArg, value: projectName),
          MenuArgumentValue<int>(argument: topArg, value: topN),
        ],
      );
    }
    else if(command == "CMF") {
      final cmfCmd = ClosestMatchFinishCommand(db);
      final defs = cmfCmd.arguments;
      final yearArg = defs[0] as IntMenuArgument;
      final projectArg = defs[1] as StringMenuArgument;
      final startYear = args.length > 1
          ? (int.tryParse(args[1]) ?? yearArg.getDefault()!)
          : yearArg.getDefault()!;
      final projectName = args.length > 2 ? args[2] : (projectArg.getDefault() ?? "");
      await cmfCmd.executor(
        console,
        [
          MenuArgumentValue<int>(argument: yearArg, value: startYear),
          MenuArgumentValue<String>(argument: projectArg, value: projectName),
        ],
      );
    }
    else if(command == "TPS") {
      final tpsCmd = TightPodiumSpanCommand(db);
      final defs = tpsCmd.arguments;
      final threshArg = defs[0] as StringMenuArgument;
      final minArg = defs[1] as IntMenuArgument;
      final projectArg = defs[2] as StringMenuArgument;
      final threshold = args.length > 1 ? args[1] : (threshArg.getDefault() ?? "0.99");
      final minCompetitors = args.length > 2
          ? (int.tryParse(args[2]) ?? minArg.getDefault()!)
          : minArg.getDefault()!;
      final projectName = args.length > 3 ? args[3] : (projectArg.getDefault() ?? "");
      await tpsCmd.executor(
        console,
        [
          MenuArgumentValue<String>(argument: threshArg, value: threshold),
          MenuArgumentValue<int>(argument: minArg, value: minCompetitors),
          MenuArgumentValue<String>(argument: projectArg, value: projectName),
        ],
      );
    }
    else if(command == "TIER") {
      final tierCmd = SeasonTierCommand(db);
      final defs = tierCmd.arguments;
      final startArg = defs[0] as IntMenuArgument;
      final endArg = defs[1] as IntMenuArgument;
      final startYear = args.length > 1
          ? (int.tryParse(args[1]) ?? startArg.getDefault()!)
          : startArg.getDefault()!;
      final endYear = args.length > 2
          ? (int.tryParse(args[2]) ?? endArg.getDefault()!)
          : endArg.getDefault()!;
      final wideArg = defs[2] as BoolMenuArgument;
      var wideTiers = wideArg.getDefault() ?? false;
      if (args.length > 3) {
        final flag = args[3].toLowerCase();
        if (flag == "wide" || flag == "true" || flag == "1") {
          wideTiers = true;
        }
        else if (flag == "classic" || flag == "false" || flag == "0") {
          wideTiers = false;
        }
        else {
          console.print("Usage: TIER [startYear] [endYear] [classic|wide]");
          return;
        }
      }
      await tierCmd.executor(
        console,
        [
          MenuArgumentValue<int>(argument: startArg, value: startYear),
          MenuArgumentValue<int>(argument: endArg, value: endYear),
          MenuArgumentValue<bool>(argument: wideArg, value: wideTiers),
        ],
      );
    }
    else if(command == "CLG") {
      final clgCmd = CoLoGdpCommand(db);
      final defs = clgCmd.arguments;
      final recentArg = defs[0] as IntMenuArgument;
      final minSideArg = defs[1] as IntMenuArgument;
      final minStagesArg = defs[2] as IntMenuArgument;
      final svgArg = defs[3] as StringMenuArgument;
      int pickInt(int index, IntMenuArgument spec) {
        if (args.length <= index) {
          return spec.getDefault()!;
        }
        return int.tryParse(args[index]) ?? spec.getDefault()!;
      }
      final recentMonths = pickInt(1, recentArg);
      final minPerSide = pickInt(2, minSideArg);
      final minStages = pickInt(3, minStagesArg);
      final svgPath = args.length > 4 ? args[4] : (svgArg.getDefault() ?? "");
      await clgCmd.executor(
        console,
        [
          MenuArgumentValue<int>(argument: recentArg, value: recentMonths),
          MenuArgumentValue<int>(argument: minSideArg, value: minPerSide),
          MenuArgumentValue<int>(argument: minStagesArg, value: minStages),
          MenuArgumentValue<String>(argument: svgArg, value: svgPath),
        ],
      );
    }
    else if(command == "RHO") {
      // Positional args follow the RHO menu order; omitted ones use defaults.
      final rhoCmd = LlrRhoEstimateCommand(db);
      final values = <MenuArgumentValue>[];
      for(var (i, def) in rhoCmd.arguments.indexed) {
        final raw = args.length > i + 1 ? args[i + 1] : null;
        if(def is IntMenuArgument) {
          values.add(MenuArgumentValue<int>(argument: def, value: int.tryParse(raw ?? "") ?? def.getDefault()!));
        }
        else if(def is StringMenuArgument) {
          values.add(MenuArgumentValue<String>(argument: def, value: raw ?? def.getDefault() ?? ""));
        }
      }
      await rhoCmd.executor(console, values);
    }
    else if(command == "RHOP") {
      // Positional args follow the RHOP menu order; omitted ones use defaults.
      final rhopCmd = LlrRhoPairsCommand(db);
      final values = <MenuArgumentValue>[];
      for(var (i, def) in rhopCmd.arguments.indexed) {
        final raw = args.length > i + 1 ? args[i + 1] : null;
        if(def is IntMenuArgument) {
          values.add(MenuArgumentValue<int>(argument: def, value: int.tryParse(raw ?? "") ?? def.getDefault()!));
        }
        else if(def is StringMenuArgument) {
          values.add(MenuArgumentValue<String>(argument: def, value: raw ?? def.getDefault() ?? ""));
        }
      }
      await rhopCmd.executor(console, values);
    }
    else if(command == "LNM") {
      // Positional args follow the LNM menu order; omitted ones use defaults.
      final lnmCmd = LlrNoiseModelCommand(db);
      final values = <MenuArgumentValue>[];
      for(var (i, def) in lnmCmd.arguments.indexed) {
        final raw = args.length > i + 1 ? args[i + 1] : null;
        if(def is StringMenuArgument) {
          values.add(MenuArgumentValue<String>(argument: def, value: raw ?? def.getDefault() ?? ""));
        }
      }
      await lnmCmd.executor(console, values);
    }
    else if(command == "MHD") {
      final mhdCmd = MatchHeatDebugCommand(db);
      final defs = mhdCmd.arguments;
      final yearArg = defs[0] as IntMenuArgument;
      final projectArg = defs[1] as StringMenuArgument;
      final year = args.length > 1
          ? (int.tryParse(args[1]) ?? yearArg.getDefault()!)
          : yearArg.getDefault()!;
      final projectName = args.length > 2 ? args[2] : (projectArg.getDefault() ?? "");
      await mhdCmd.executor(
        console,
        [
          MenuArgumentValue<int>(argument: yearArg, value: year),
          MenuArgumentValue<String>(argument: projectArg, value: projectName),
        ],
      );
    }
    else if(command == "IC3") {
      await IcoreClassifierGmCommand(db).executor(console, []);
    }
    else if(command == "YGC") {
      final ygcCmd = YearGroupCountsCommand(db);
      final defs = ygcCmd.arguments;
      final yearArg = defs[0] as IntMenuArgument;
      final projectArg = defs[1] as StringMenuArgument;
      final ladyArg = defs[2] as BoolMenuArgument;
      final year = args.length > 1
          ? (int.tryParse(args[1]) ?? yearArg.getDefault()!)
          : yearArg.getDefault()!;
      if(args.length > 1 && int.tryParse(args[1]) == null) {
        console.print("Usage: YGC [year] [projectName] [lady]");
        console.print("Example: YGC 2026 \"L2s Main LLR\" lady");
        return;
      }
      var projectName = projectArg.getDefault() ?? "";
      var ladyOnly = ladyArg.getDefault() ?? false;
      bool? parseLady(String raw) {
        final flag = raw.toLowerCase();
        if(flag == "lady" || flag == "true" || flag == "1") {
          return true;
        }
        if(flag == "all" || flag == "false" || flag == "0") {
          return false;
        }
        return null;
      }
      if(args.length > 2) {
        final ladyFlag = parseLady(args[2]);
        if(ladyFlag != null) {
          ladyOnly = ladyFlag;
        }
        else {
          projectName = args[2];
        }
      }
      if(args.length > 3) {
        final ladyFlag = parseLady(args[3]);
        if(ladyFlag == null) {
          console.print("Usage: YGC [year] [projectName] [lady]");
          console.print("Example: YGC 2026 \"L2s Main LLR\" lady");
          return;
        }
        ladyOnly = ladyFlag;
      }
      await ygcCmd.executor(
        console,
        [
          MenuArgumentValue<int>(argument: yearArg, value: year),
          MenuArgumentValue<String>(argument: projectArg, value: projectName),
          MenuArgumentValue<bool>(argument: ladyArg, value: ladyOnly),
        ],
      );
    }
    else if(command == "RW") {
      final rwCmd = RoadWarriorCommand(db);
      final defs = rwCmd.arguments;
      final yearArg = defs[0] as IntMenuArgument;
      final projectArg = defs[1] as StringMenuArgument;
      final topArg = defs[2] as IntMenuArgument;
      final year = args.length > 1
          ? (int.tryParse(args[1]) ?? yearArg.getDefault()!)
          : yearArg.getDefault()!;
      if(args.length > 1 && int.tryParse(args[1]) == null) {
        console.print("Usage: RW [year] [projectName] [topN]");
        console.print("Example: RW 2026 \"L2s Main LLR\" 25");
        return;
      }
      final projectName = args.length > 2 ? args[2] : (projectArg.getDefault() ?? "");
      final topN = args.length > 3
          ? (int.tryParse(args[3]) ?? topArg.getDefault()!)
          : topArg.getDefault()!;
      await rwCmd.executor(
        console,
        [
          MenuArgumentValue<int>(argument: yearArg, value: year),
          MenuArgumentValue<String>(argument: projectArg, value: projectName),
          MenuArgumentValue<int>(argument: topArg, value: topN),
        ],
      );
    }
    else if(command == "FTC") {
      // FTC [seasonStartYear] [project]; 0 = every season.
      final ftcCmd = FloridaTripleCrownCommand(db);
      final defs = ftcCmd.arguments;
      final yearArg = defs[0] as IntMenuArgument;
      final projectArg = defs[1] as StringMenuArgument;
      final year = args.length > 1
          ? (int.tryParse(args[1]) ?? yearArg.getDefault()!)
          : yearArg.getDefault()!;
      final projectName = args.length > 2 ? args[2] : (projectArg.getDefault() ?? "");
      await ftcCmd.executor(
        console,
        [
          MenuArgumentValue<int>(argument: yearArg, value: year),
          MenuArgumentValue<String>(argument: projectArg, value: projectName),
        ],
      );
    }
    else {
      console.print("Unsupported launch command: $command");
    }
    return;
  }

  await menuLoop(console, [
    // TomCastroCommand(db),
    //MatchBumpGmsCommand(db),
    //DoesMyQueryWorkCommand(db),
    //Lady90PercentFinishesCommand(db),
    GenerateInvitationalInvitesCommand(db),
    AnalyzeIcoreDumpCommand(db),
    ImportIcoreDumpCommand(db),
    //WinningPointsByDateCommand(db),
    //StageSizeAnalysisCommand(db),
    //StageCountsByYearCommand(db),
    // PredictionsToOddsCommand(db),
    // PredictionPercentagesCommand(db),
    // EloInflationAnalysisCommand(db),
    // SpeedAccuracyBifectaCommand(db),
    // TiesCommand(db),
    // FindMiffTestMatchesCommand(db),
    //EloInflationAnalysisCommand(db),
    //SpeedAccuracyBifectaCommand(db),
    TiesCommand(db),
    ImportMatchCommand(db),
    ImportMatchCsvCommand(db),
    // CheckLocationProportionCommand(db),
    // StateShootersCommand(db),
    ImportMiffsCommand(db),
    ExportMiffsCommand(db),
    // FindAdrianRandleCommand(db),
    // SetMatchDatesCommand(db),
    // LadyRatingAnalysisCommand(db),
    // FixFutureMatchSportNamesCommand(db),
    OpenStyleAnalysisCommand(db),
    Glicko2RatingGapCommand(db),
    LongShotPlaceCommand(db),
    RStartPriorCommand(db),
    RatingDemographicsByClassCommand(db),
    CareerFieldAdjustedMetricsCommand(db),
    BacktestRatersCommand(db),
    TopRatedFinishSpreadCommand(db),
    AreaMatchResearchCommand(db),
    CoLoNationalsOverlapCommand(db),
    DivisionHandicapCommand(db),
    DivisionLinkBridgeCommand(db),
    FinishStreaksCommand(db),
    DistinguishedGrandmasterCommand(db),
    RatingProjectCorrespondenceCommand(db),
    EliteHeadToHeadCommand(db),
    LocoCorrespondenceCommand(db),
    ShotBothYearsCommand(db),
    LocoCrossoverCommand(db),
    MajorEntryCountsCommand(db),
    ScoringCloseFlipsCommand(db),
    MatchSlopeCommand(db),
    DistinctAreaChampionsCommand(db),
    TightPodiumSpanCommand(db),
    ClosestMatchFinishCommand(db),
    WeekendDoubleRatingsCommand(db),
    BombFailToFinishCommand(db),
    MostStagesInMonthCommand(db),
    NationalsPointsChampionCommand(db),
    MatchHeatDebugCommand(db),
    StageReferenceHitFactorCommand(db),
    SeasonTierCommand(db),
    CoLoGdpCommand(db),
    LlrRhoEstimateCommand(db),
    LlrRhoPairsCommand(db),
    LlrNoiseModelCommand(db),
    FloridaTripleCrownCommand(db),
    IcoreClassifierGmCommand(db),
    YearGroupCountsCommand(db),
    RoadWarriorCommand(db),
    QuitCommand(),
  ], menuHeader: "DB Oneoffs ${VersionInfo.version}", commandSelected: (command) async {
    switch(command.command?.runtimeType) {
      case QuitCommand:
        return false;
      default:
        return true;
    }
  });
}

class QuitCommand extends MenuCommand {
  @override
  final String key = "Q";
  @override
  final String title = "Quit";
}
