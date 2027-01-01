/*
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */

/// Diagnoses which part of the LLR noise model is mis-scaled.
///
/// Reads the stored per-event diagnostics of an LLR project (the rater is not
/// re-run) and reports the filter's standardized innovation
/// z = innovation / sqrt(priorVariance + totalObsNoise) by competitor
/// experience and by finish, its shape (kurtosis, QQ, Student-t fit),
/// first-match calibration, the veteran physical-noise ratio, and a budget of
/// what holds per-competitor variance V up for experienced competitors.
///
/// Experience is the ordinal of the rated event within the competitor's
/// history in that rating group: 1 is the first rated event.
///
/// Launch: dart run bin/db_oneoffs.dart LNM [projectName] [outputDir] [groupFilter]

import "dart:io";
import "dart:math";

import "package:collection/collection.dart";
import "package:isar_community/isar.dart";
import "package:dart_console/dart_console.dart";
import "package:shooting_sports_analyst/console/repl.dart";
import "package:shooting_sports_analyst/data/database/analyst_database.dart";
import "package:shooting_sports_analyst/data/database/match/rating_project_database.dart";
import "package:shooting_sports_analyst/data/database/schema/ratings/db_rating_event.dart";
import "package:shooting_sports_analyst/data/ranking/raters/latentlog/latent_log_rater.dart";

import "base.dart";

const String kDefaultLnmProjectName = "L2s Main LLR";
const String kDefaultLnmOutputDir = "research/llr-noise-model";

/// Experience buckets by event ordinal (lower bound inclusive).
const List<int> _kExperienceLows = [1, 2, 3, 5, 10, 20];
const List<String> _kExperienceLabels = ["1", "2", "3-4", "5-9", "10-19", "20+"];

/// Finish buckets by finish ratio (lower bound inclusive), best first.
const List<double> _kFinishLows = [0.90, 0.80, 0.70, 0.60, 0.50, 0.40, 0.0];
const List<String> _kFinishLabels = [">=90", "80-90", "70-80", "60-70", "50-60", "40-50", "<40"];

/// First-event prior buckets by ownVariance in SV. USPSA priors are
/// 0.35-0.36 (GM/M/A), 0.41 (B), 0.63 (C), 0.86 (D), and 1.0 (U) times
/// startingVariance.
const List<double> _kPriorLows = [0, 9.5, 12, 18, 23];
const List<String> _kPriorLabels = ["GM/M/A (<9.5)", "B (9.5-12)", "C (12-18)", "D (18-23)", "U (>=23)"];

/// ownVariance histogram edges in SV.
const List<double> _kVarianceEdges = [1, 1.5, 2, 2.5, 3, 4, 5, 7, 10, 15];

const List<double> _kQqProbs = [0.01, 0.05, 0.25, 0.50, 0.75, 0.95, 0.99];
const List<double> _kQqNormal = [-2.3263, -1.6449, -0.6745, 0.0, 0.6745, 1.6449, 2.3263];

/// Normal reference values.
const double _kNormalMedianAbs = 0.6745;

class LlrNoiseModelCommand extends DbOneoffCommand {
  LlrNoiseModelCommand(AnalystDatabase db) : super(db);

  @override
  final String key = "LNM";

  @override
  final String title = "LLR Noise Model Diagnostics";

  @override
  String? get description =>
      "Diagnose which part of the LLR noise model is mis-scaled from stored per-event innovation diagnostics.";

  @override
  List<MenuArgument> get arguments => [
        StringMenuArgument(label: "Project name", defaultValue: kDefaultLnmProjectName),
        StringMenuArgument(label: "Output directory", defaultValue: kDefaultLnmOutputDir),
        StringMenuArgument(
          label: "Group filter (uuid or name substring, empty = all)",
          defaultValue: "",
        ),
      ];

  @override
  Future<void> executor(Console console, List<MenuArgumentValue> arguments) async {
    String pickString(int i, String fallback) {
      if (arguments.length <= i) {
        return fallback;
      }
      return arguments[i].value as String;
    }

    await _run(
      db,
      console,
      projectName: pickString(0, kDefaultLnmProjectName),
      outputDir: pickString(1, kDefaultLnmOutputDir),
      groupFilter: pickString(2, ""),
    );
  }
}

/// One rated event's diagnostics. Variances are in SV units unless noted.
class _Ev {
  final int groupIndex;
  final int ordinal;
  final double z;

  /// Raw innovation in log units.
  final double innovation;
  final double finish;
  final double ownVariance;
  final double priorVariance;
  final double totalNoise;
  final double observationNoise;
  final double effectiveDispersion;
  final double baselineVar;
  final double tailNoise;
  final double noveltyNoise;
  final double weakField;
  final double trendInjection;
  final double timeVariance;
  final double kalmanGain;

  /// Shock injection γ·max(0, e_phys² − totalNoise).
  final double shock;

  /// Committed posterior variance after this event, from the stored display SD.
  final double posterior;
  final double weight;

  _Ev({
    required this.groupIndex,
    required this.ordinal,
    required this.z,
    required this.innovation,
    required this.finish,
    required this.ownVariance,
    required this.priorVariance,
    required this.totalNoise,
    required this.observationNoise,
    required this.effectiveDispersion,
    required this.baselineVar,
    required this.tailNoise,
    required this.noveltyNoise,
    required this.weakField,
    required this.trendInjection,
    required this.timeVariance,
    required this.kalmanGain,
    required this.shock,
    required this.posterior,
    required this.weight,
  });

  int get experienceBucket {
    for (int i = _kExperienceLows.length - 1; i >= 0; i--) {
      if (ordinal >= _kExperienceLows[i]) {
        return i;
      }
    }
    return 0;
  }

  int get finishBucket => _finishBucketOf(finish);

  /// The finish the filter expected before the match: ln S − innovation = R − B.
  double get expectedFinish => finish * exp(-innovation);

  int get expectedFinishBucket => _finishBucketOf(expectedFinish);
}

int _finishBucketOf(double ratio) {
  for (int i = 0; i < _kFinishLows.length; i++) {
    if (ratio >= _kFinishLows[i]) {
      return i;
    }
  }
  return _kFinishLows.length - 1;
}

/// Summary statistics of a set of z values.
class _ZStats {
  final int n;
  final double meanZ;
  final double meanZ2;
  final double medianAbs;
  final double over2;
  final double over3;
  final double meanWeight;
  final double downweighted;

  _ZStats({
    required this.n,
    required this.meanZ,
    required this.meanZ2,
    required this.medianAbs,
    required this.over2,
    required this.over3,
    required this.meanWeight,
    required this.downweighted,
  });

  /// (median|z| / 0.6745)², a tail-robust z variance.
  double get robustZ2 => pow(medianAbs / _kNormalMedianAbs, 2).toDouble();

  factory _ZStats.of(List<_Ev> events) {
    if (events.isEmpty) {
      return _ZStats(
        n: 0,
        meanZ: double.nan,
        meanZ2: double.nan,
        medianAbs: double.nan,
        over2: double.nan,
        over3: double.nan,
        meanWeight: double.nan,
        downweighted: double.nan,
      );
    }
    final n = events.length;
    final abs = events.map((e) => e.z.abs()).sorted((a, b) => a.compareTo(b));
    return _ZStats(
      n: n,
      meanZ: events.map((e) => e.z).sum / n,
      meanZ2: events.map((e) => e.z * e.z).sum / n,
      medianAbs: _quantile(abs, 0.5),
      over2: events.where((e) => e.z.abs() > 2).length / n,
      over3: events.where((e) => e.z.abs() > 3).length / n,
      meanWeight: events.map((e) => e.weight).sum / n,
      downweighted: events.where((e) => e.weight < 1).length / n,
    );
  }

  static const csvColumns =
      "n,mean_z,mean_z2,median_abs_z,robust_z2,frac_abs_z_gt2,frac_abs_z_gt3,mean_weight,frac_downweighted";

  String toCsv() => [
        n,
        _f(meanZ),
        _f(meanZ2),
        _f(medianAbs),
        _f(robustZ2),
        _f(over2, 5),
        _f(over3, 5),
        _f(meanWeight),
        _f(downweighted, 5),
      ].join(",");
}

/// Mean noise components of a set of events, in SV.
String _noiseCsv(List<_Ev> events) {
  double m(double Function(_Ev) f) => events.isEmpty ? double.nan : events.map(f).sum / events.length;
  return [
    _f(m((e) => e.ownVariance), 3),
    _f(m((e) => e.priorVariance), 3),
    _f(m((e) => e.effectiveDispersion), 3),
    _f(m((e) => e.baselineVar), 3),
    _f(m((e) => e.tailNoise), 3),
    _f(m((e) => e.noveltyNoise), 3),
    _f(m((e) => e.weakField), 3),
    _f(m((e) => e.totalNoise), 3),
  ].join(",");
}

const _kNoiseColumns =
    "mean_own_v_sv,mean_prior_v_sv,mean_eff_disp_sv,mean_baseline_var_sv,mean_tail_sv,mean_novelty_sv,"
    "mean_weak_sv,mean_total_noise_sv";

Future<void> _run(
  AnalystDatabase db,
  Console console, {
  required String projectName,
  required String outputDir,
  required String groupFilter,
}) async {
  final project = await db.getRatingProjectByName(projectName);
  if (project == null) {
    console.print("Rating project not found: $projectName");
    return;
  }
  final algorithm = project.settings.algorithm;
  if (algorithm is! LatentLogRater) {
    console.print("Project $projectName is not a Latent Log project.");
    return;
  }
  if (!project.dbGroups.isLoaded) {
    await project.dbGroups.load();
  }

  final settings = algorithm.settings;
  final sv = settings.sportVariance;
  final groups = project.groups.where((g) {
    if (groupFilter.isEmpty) {
      return true;
    }
    final needle = groupFilter.toLowerCase();
    return g.uuid.toLowerCase() == needle || g.name.toLowerCase().contains(needle);
  }).toList();
  if (groups.isEmpty) {
    console.print("No rating groups match '$groupFilter'.");
    return;
  }

  final report = StringBuffer();
  report.writeln("Project: $projectName");
  report.writeln("sportVariance=${settings.sportVariance} startingVariance=${settings.startingVariance} "
      "(${_f(settings.startingVariance / sv, 2)} SV) maximumVariance=${settings.maximumVariance} "
      "(${_f(settings.maximumVariance / sv, 2)} SV) skillDriftRate=${settings.skillDriftRate} "
      "(${_f(settings.skillDriftRate / sv, 3)} SV/year)");
  report.writeln("tailNoiseStartPercent=${settings.tailNoiseStartPercent} tailNoiseVariance=${settings.tailNoiseVariance} "
      "(${_f(settings.tailNoiseVariance / sv, 2)} SV) noveltyVariance=${settings.noveltyVariance} "
      "(${_f(settings.noveltyVariance / sv, 2)} SV) weakFieldVariance=${settings.weakFieldVariance}");
  report.writeln("studentTNu=${settings.studentTNu} cutoffs up=${settings.studentTCutoffUpperZ} "
      "down=${settings.studentTCutoffLowerZ} surpriseAdaptationRate=${settings.surpriseAdaptationRate} "
      "momentumAdaptationRate=${settings.momentumAdaptationRate} dispersionAdaptationRate=${settings.dispersionAdaptationRate} "
      "startingDispersion=${settings.startingDispersion} (${_f(settings.startingDispersion / sv, 3)} SV)");
  report.writeln("Groups: ${groups.map((g) => g.name).join(", ")}");
  console.print(report.toString());

  final events = <_Ev>[];

  /// Each competitor's last event, for competitors with 10+ rated events.
  final lastEvents = <_Ev>[];
  int skippedNonRating = 0;
  int skippedNoDiagnostics = 0;
  int ratingCount = 0;
  double posteriorDiscrepancy = 0;
  final loadStart = DateTime.now();

  for (var (groupIndex, group) in groups.indexed) {
    final ratingsRes = project.getRatingsSync(group);
    if (ratingsRes.isErr()) {
      console.print("Skipping ${group.name}; failed to load ratings.");
      continue;
    }
    final ratings = ratingsRes.unwrap();
    console.print("Loading ${group.name}: ${ratings.length} ratings");
    for (var (ratingIndex, rating) in ratings.indexed) {
      if (ratingIndex > 0 && ratingIndex % 10000 == 0) {
        final elapsed = DateTime.now().difference(loadStart).inSeconds;
        console.print("  ${group.name}: $ratingIndex/${ratings.length} ratings, ${events.length} events, ${elapsed}s");
      }
      ratingCount++;
      final dbEvents = rating.events.filter().sortByDateAndStageNumber().findAllSync();
      int ordinal = 0;
      _Ev? last;
      for (final event in dbEvents) {
        if (event.nonRatingResultReason != null) {
          skippedNonRating++;
          continue;
        }
        final values = <String, double>{};
        for (final element in event.infoData) {
          final v = element.doubleValue;
          if (v != null) {
            values[element.name] = v;
          }
        }
        final z = values["innovationZScore"];
        final innovation = values["innovation"];
        final finishPercent = values["finishPercent"];
        final ownVariance = values["ownVariance"];
        final priorVariance = values["priorVariance"];
        final totalNoise = values["totalNoise"];
        final observationNoise = values["observationNoise"];
        final effectiveDispersion = values["effectiveDispersion"];
        final kalmanGain = values["kalmanGain"];
        final ePhys = values["ePhysSquared"];
        final displaySd = values["variance"];
        if (z == null ||
            innovation == null ||
            finishPercent == null ||
            ownVariance == null ||
            priorVariance == null ||
            totalNoise == null ||
            observationNoise == null ||
            effectiveDispersion == null ||
            kalmanGain == null ||
            ePhys == null ||
            displaySd == null) {
          skippedNoDiagnostics++;
          continue;
        }
        ordinal++;
        final shock = settings.surpriseAdaptationRate * max(0.0, ePhys - totalNoise);
        final posterior = pow(displaySd / settings.scaleFactor, 2) / sv;
        posteriorDiscrepancy += (posterior - min(settings.maximumVariance / sv, priorVariance * (1 - kalmanGain) + shock)).abs();
        final ev = _Ev(
          groupIndex: groupIndex,
          ordinal: ordinal,
          z: z,
          innovation: innovation,
          finish: finishPercent / 100.0,
          ownVariance: ownVariance,
          priorVariance: priorVariance,
          totalNoise: totalNoise,
          observationNoise: observationNoise,
          effectiveDispersion: effectiveDispersion,
          baselineVar: values["baselineVar"] ?? 0,
          tailNoise: values["tailNoise"] ?? 0,
          noveltyNoise: values["noveltyNoise"] ?? 0,
          weakField: values["weakField"] ?? 0,
          trendInjection: values["trendInjection"] ?? 0,
          timeVariance: values["timeVariance"] ?? 0,
          kalmanGain: kalmanGain,
          shock: shock,
          posterior: posterior.toDouble(),
          weight: values["weight"] ?? 1,
        );
        events.add(ev);
        last = ev;
      }
      if (last != null && last.ordinal >= 10) {
        lastEvents.add(last);
      }
    }
  }

  final load = StringBuffer();
  load.writeln("Loaded ${events.length} rated events from $ratingCount ratings "
      "(${DateTime.now().difference(loadStart).inSeconds}s). Skipped $skippedNonRating non-rating, "
      "$skippedNoDiagnostics without diagnostics.");
  load.writeln("Mean |stored posterior − recomputed posterior| = "
      "${_f(posteriorDiscrepancy / max(1, events.length), 5)} SV (checks the shock reconstruction).");
  console.print(load.toString());
  report.write(load);
  if (events.isEmpty) {
    return;
  }

  final dir = Directory(outputDir);
  if (!dir.existsSync()) {
    dir.createSync(recursive: true);
  }

  final overall = _ZStats.of(events);
  report.writeln("All rated events: n=${overall.n} mean z²=${_f(overall.meanZ2, 3)} median|z|=${_f(overall.medianAbs, 3)} "
      "robust z²=${_f(overall.robustZ2, 3)} |z|>3=${_pct(overall.over3)} mean z=${_f(overall.meanZ, 3)}");
  report.writeln();

  // 1. z by experience.
  final byExperience = List.generate(_kExperienceLabels.length, (_) => <_Ev>[]);
  final byFinish = List.generate(_kFinishLabels.length, (_) => <_Ev>[]);
  final byCell = List.generate(_kExperienceLabels.length, (_) => List.generate(_kFinishLabels.length, (_) => <_Ev>[]));
  for (final e in events) {
    byExperience[e.experienceBucket].add(e);
    byFinish[e.finishBucket].add(e);
    byCell[e.experienceBucket][e.finishBucket].add(e);
  }

  report.writeln("## 1. z by experience (event ordinal; normal: mean z² 1, median|z| 0.674, |z|>3 0.27%)");
  report.writeln("bucket   n        mean z²  robust z²  median|z|  |z|>3    mean z   mean V   mean tot");
  final expCsv = StringBuffer("bucket,${_ZStats.csvColumns},$_kNoiseColumns\n");
  for (var (i, list) in byExperience.indexed) {
    final s = _ZStats.of(list);
    expCsv.writeln("${_kExperienceLabels[i]},${s.toCsv()},${_noiseCsv(list)}");
    report.writeln("${_kExperienceLabels[i].padRight(8)} ${s.n.toString().padRight(8)} ${_f(s.meanZ2, 3).padRight(8)} "
        "${_f(s.robustZ2, 3).padRight(10)} ${_f(s.medianAbs, 3).padRight(10)} ${_pct(s.over3).padRight(8)} "
        "${_f(s.meanZ, 3).padRight(8)} ${_f(_mean(list, (e) => e.ownVariance), 2).padRight(8)} "
        "${_f(_mean(list, (e) => e.totalNoise), 2)}");
  }
  File("$outputDir/z_by_experience.csv").writeAsStringSync(expCsv.toString());
  report.writeln();

  // 2. z by finish, split by innovation sign.
  report.writeln("## 2. z by finish ratio and innovation sign (each half-normal: mean z² 1, |z|>3 0.27%)");
  report.writeln("finish  sign  n        share   mean z²  robust z²  |z|>3    tail share  mean tail SV");
  final totalTail = events.where((e) => e.z.abs() > 3).length;
  final finCsv = StringBuffer("finish,sign,share_of_bucket,share_of_abs_z_gt3,${_ZStats.csvColumns},$_kNoiseColumns\n");
  for (var (i, list) in byFinish.indexed) {
    for (final sign in ["all", "+", "-"]) {
      final subset = sign == "all" ? list : list.where((e) => sign == "+" ? e.innovation > 0 : e.innovation <= 0).toList();
      final s = _ZStats.of(subset);
      final share = subset.length / max(1, list.length);
      final tailShare = subset.where((e) => e.z.abs() > 3).length / max(1, totalTail);
      finCsv.writeln("${_kFinishLabels[i]},$sign,${_f(share)},${_f(tailShare)},${s.toCsv()},${_noiseCsv(subset)}");
      report.writeln("${_kFinishLabels[i].padRight(7)} ${sign.padRight(5)} ${s.n.toString().padRight(8)} "
          "${_pct(share).padRight(7)} ${_f(s.meanZ2, 3).padRight(8)} ${_f(s.robustZ2, 3).padRight(10)} "
          "${_pct(s.over3).padRight(8)} ${_pct(tailShare).padRight(11)} ${_f(_mean(subset, (e) => e.tailNoise), 2)}");
    }
  }
  File("$outputDir/z_by_finish.csv").writeAsStringSync(finCsv.toString());

  // Bucketing on the realized finish conditions on the outcome, which pushes
  // z² up in the extreme buckets even under a correct model. Expected finish
  // (exp(R − B)) is fixed before the match, so it carries no such selection.
  report.writeln();
  report.writeln("z by expected finish exp(R − B) (no selection on the outcome)");
  report.writeln("expected  exp    n        mean z²  robust z²  |z|>3    tail share  mean z   frac realized<40");
  final expFinCsv = StringBuffer("expected_finish,experience,share_of_abs_z_gt3,frac_realized_lt40,${_ZStats.csvColumns},$_kNoiseColumns\n");
  for (int i = 0; i < _kFinishLabels.length; i++) {
    for (final expLabel in ["all", "1", "2-9", "10+"]) {
      final subset = events.where((e) {
        if (e.expectedFinishBucket != i) {
          return false;
        }
        return switch (expLabel) {
          "1" => e.ordinal == 1,
          "2-9" => e.ordinal >= 2 && e.ordinal < 10,
          "10+" => e.ordinal >= 10,
          _ => true,
        };
      }).toList();
      final s = _ZStats.of(subset);
      final tailShare = subset.where((e) => e.z.abs() > 3).length / max(1, totalTail);
      final realizedLow = subset.where((e) => e.finish < 0.40).length / max(1, subset.length);
      expFinCsv.writeln("${_kFinishLabels[i]},$expLabel,${_f(tailShare)},${_f(realizedLow)},${s.toCsv()},${_noiseCsv(subset)}");
      report.writeln("${_kFinishLabels[i].padRight(9)} ${expLabel.padRight(6)} ${s.n.toString().padRight(8)} "
          "${_f(s.meanZ2, 3).padRight(8)} ${_f(s.robustZ2, 3).padRight(10)} ${_pct(s.over3).padRight(8)} "
          "${_pct(tailShare).padRight(11)} ${_f(s.meanZ, 3).padRight(8)} ${_pct(realizedLow)}");
    }
  }
  File("$outputDir/z_by_expected_finish.csv").writeAsStringSync(expFinCsv.toString());

  final cellCsv = StringBuffer("experience,finish,sign,${_ZStats.csvColumns},$_kNoiseColumns\n");
  report.writeln();
  report.writeln("Mean z² by experience (rows) and finish (columns)");
  report.writeln("exp      ${_kFinishLabels.map((l) => l.padRight(8)).join(" ")}");
  for (var (i, row) in byCell.indexed) {
    final cells = <String>[];
    for (var (j, list) in row.indexed) {
      for (final sign in ["all", "+", "-"]) {
        final subset = sign == "all" ? list : list.where((e) => sign == "+" ? e.innovation > 0 : e.innovation <= 0).toList();
        cellCsv.writeln("${_kExperienceLabels[i]},${_kFinishLabels[j]},$sign,${_ZStats.of(subset).toCsv()},${_noiseCsv(subset)}");
      }
      cells.add(_f(_ZStats.of(list).meanZ2, 2).padRight(8));
    }
    report.writeln("${_kExperienceLabels[i].padRight(8)} ${cells.join(" ")}");
  }
  File("$outputDir/z_by_experience_finish.csv").writeAsStringSync(cellCsv.toString());
  report.writeln();

  // 3. Shape.
  final veteranCell = events.where((e) => e.ordinal >= 20 && e.finish >= 0.70).toList();
  final firstEvents = events.where((e) => e.ordinal == 1).toList();
  final shapeSets = <String, List<_Ev>>{
    "all": events,
    "20+ & finish>=70": veteranCell,
    "20+ & finish>=70, z>0": veteranCell.where((e) => e.innovation > 0).toList(),
    "20+ & finish>=70, z<=0": veteranCell.where((e) => e.innovation <= 0).toList(),
    "20+ all finishes": byExperience.last,
    "first event": firstEvents,
    "finish>=70": events.where((e) => e.finish >= 0.70).toList(),
  };
  report.writeln("## 3. Shape of z");
  report.writeln("set                       n        mean     var      ex.kurt  q01     q05     q25     q50     q75     q95     q99");
  report.writeln("normal                    -        0        1        0        ${_kQqNormal.map((q) => _f(q, 3).padRight(7)).join(" ")}");
  final shapeCsv = StringBuffer("set,n,mean,variance,excess_kurtosis,${_kQqProbs.map((p) => "q${(p * 100).round()}").join(",")}\n");
  shapeCsv.writeln("normal,,0,1,0,${_kQqNormal.map((q) => _f(q)).join(",")}");
  for (final entry in shapeSets.entries) {
    final zs = entry.value.map((e) => e.z).sorted((a, b) => a.compareTo(b));
    if (zs.isEmpty) {
      continue;
    }
    final n = zs.length;
    final mean = zs.sum / n;
    double m2 = 0;
    double m4 = 0;
    for (final z in zs) {
      final d = z - mean;
      m2 += d * d;
      m4 += d * d * d * d;
    }
    m2 /= n;
    m4 /= n;
    final kurt = m4 / (m2 * m2) - 3;
    final qs = _kQqProbs.map((p) => _quantile(zs, p)).toList();
    shapeCsv.writeln("${entry.key},$n,${_f(mean)},${_f(m2)},${_f(kurt)},${qs.map((q) => _f(q)).join(",")}");
    report.writeln("${entry.key.padRight(25)} ${n.toString().padRight(8)} ${_f(mean, 3).padRight(8)} ${_f(m2, 3).padRight(8)} "
        "${_f(kurt, 2).padRight(8)} ${qs.map((q) => _f(q, 3).padRight(7)).join(" ")}");
  }
  File("$outputDir/shape.csv").writeAsStringSync(shapeCsv.toString());
  report.writeln();

  // Student-t fits on a ν grid, with the scale profiled out and with unit scale.
  report.writeln("Student-t fit by ML on ν ∈ [2.25, 30] (step 0.25). Free scale s is profiled by EM.");
  report.writeln("Rater weight min(1, (ν+c²)/(ν+z²)) equals the fitted t's IRLS weight when ν_rater = ν̂·ŝ² and c = ŝ.");
  report.writeln("set                       n        ν̂(free) ŝ       ν_rater c=ŝ     ΔLL/n vs N  ν̂(s=1)  ΔLL/n vs N(0,1)");
  final tCsv = StringBuffer("set,nu,scale_free,loglik_free_per_n,loglik_unit_per_n\n");
  final tSummaryCsv = StringBuffer("set,n,nu_hat_free,scale_hat,nu_rater_equiv,cutoff_equiv,normal_scale,"
      "dll_per_n_vs_normal_free,nu_hat_unit,dll_per_n_vs_std_normal\n");
  for (final name in ["all", "20+ & finish>=70", "20+ & finish>=70, z>0", "20+ & finish>=70, z<=0", "first event"]) {
    final zs = shapeSets[name]!.map((e) => e.z).toList();
    if (zs.length < 50) {
      continue;
    }
    // Sign-split halves are fit as a symmetric t on |z|, which has the same likelihood shape.
    final n = zs.length;
    final normalScale2 = zs.map((z) => z * z).sum / n;
    final normalLl = -0.5 * log(2 * pi * normalScale2) - 0.5;
    final stdNormalLl = -0.5 * log(2 * pi) - 0.5 * normalScale2;
    double bestNu = double.nan;
    double bestScale = double.nan;
    double bestLl = double.negativeInfinity;
    double bestUnitNu = double.nan;
    double bestUnitLl = double.negativeInfinity;
    for (double nu = 2.25; nu <= 30.0001; nu += 0.25) {
      final scale = _tScaleEm(zs, nu);
      final ll = _tLogLik(zs, nu, scale) / n;
      final unitLl = _tLogLik(zs, nu, 1.0) / n;
      tCsv.writeln("$name,${_f(nu, 2)},${_f(scale)},${_f(ll, 5)},${_f(unitLl, 5)}");
      if (ll > bestLl) {
        bestLl = ll;
        bestNu = nu;
        bestScale = scale;
      }
      if (unitLl > bestUnitLl) {
        bestUnitLl = unitLl;
        bestUnitNu = nu;
      }
    }
    final nuRater = bestNu * bestScale * bestScale;
    tSummaryCsv.writeln("$name,$n,${_f(bestNu, 2)},${_f(bestScale)},${_f(nuRater, 3)},${_f(bestScale)},"
        "${_f(sqrt(normalScale2))},${_f(bestLl - normalLl, 5)},${_f(bestUnitNu, 2)},${_f(bestUnitLl - stdNormalLl, 5)}");
    report.writeln("${name.padRight(25)} ${n.toString().padRight(8)} ${_f(bestNu, 2).padRight(7)} ${_f(bestScale, 3).padRight(7)} "
        "${_f(nuRater, 2).padRight(7)} ${_f(bestScale, 3).padRight(7)} ${_f(bestLl - normalLl, 4).padRight(11)} "
        "${_f(bestUnitNu, 2).padRight(8)} ${_f(bestUnitLl - stdNormalLl, 4)}");
  }
  File("$outputDir/t_fit_profile.csv").writeAsStringSync(tCsv.toString());
  File("$outputDir/t_fit.csv").writeAsStringSync(tSummaryCsv.toString());
  report.writeln("Configured: ν=${settings.studentTNu}, c_up=${settings.studentTCutoffUpperZ}, c_down=${settings.studentTCutoffLowerZ}.");
  for (final name in ["all", "20+ & finish>=70"]) {
    final s = _ZStats.of(shapeSets[name]!);
    final pos = _ZStats.of(shapeSets[name]!.where((e) => e.innovation > 0).toList());
    final neg = _ZStats.of(shapeSets[name]!.where((e) => e.innovation <= 0).toList());
    report.writeln("Downweighted ($name): ${_pct(s.downweighted)} overall, ${_pct(pos.downweighted)} of positive, "
        "${_pct(neg.downweighted)} of negative; mean weight ${_f(pos.meanWeight, 3)} / ${_f(neg.meanWeight, 3)}.");
  }
  report.writeln();

  // 4. First-match calibration.
  report.writeln("## 4. First-event calibration (innovation² vs stored totalNoise; multipliers make mean z² = 1)");
  report.writeln("stratum                  n       mean z²  E[e²]/E[T]  bias²/E[e²]  prior×    obs-noise×  mean V   mean obs");
  final firstCsv = StringBuffer("stratum,n,mean_z2,robust_z2,frac_abs_z_gt3,mean_innovation,mean_innovation_sq_sv,mean_total_noise_sv,"
      "ratio_of_means,bias_share,prior_multiplier,obs_noise_multiplier,mean_prior_v_sv,mean_obs_noise_sv,mean_tail_sv,mean_novelty_sv\n");
  final firstStrata = <String, List<_Ev>>{
    "all first events": firstEvents,
    "finish>=40": firstEvents.where((e) => e.finish >= 0.40).toList(),
    "finish<40": firstEvents.where((e) => e.finish < 0.40).toList(),
    "finish>=70": firstEvents.where((e) => e.finish >= 0.70).toList(),
    for (var (i, label) in _kPriorLabels.indexed)
      "prior $label": firstEvents.where((e) {
        final hi = i + 1 < _kPriorLows.length ? _kPriorLows[i + 1] : double.infinity;
        return e.ownVariance >= _kPriorLows[i] && e.ownVariance < hi;
      }).toList(),
    "second events": byExperience[1],
  };
  for (final entry in firstStrata.entries) {
    final list = entry.value;
    if (list.isEmpty) {
      continue;
    }
    final s = _ZStats.of(list);
    final meanInnov = _mean(list, (e) => e.innovation);
    final meanE2 = _mean(list, (e) => e.innovation * e.innovation) / sv;
    final meanT = _mean(list, (e) => e.totalNoise);
    final biasShare = meanInnov * meanInnov / sv / meanE2;
    final priorMult = _solveMultiplier(list, (e, k) => e.innovation * e.innovation / sv / (k * e.priorVariance + e.observationNoise));
    final obsMult = _solveMultiplier(list, (e, k) => e.innovation * e.innovation / sv / (e.priorVariance + k * e.observationNoise));
    firstCsv.writeln("${entry.key},${s.n},${_f(s.meanZ2)},${_f(s.robustZ2)},${_f(s.over3, 5)},${_f(meanInnov, 5)},${_f(meanE2)},"
        "${_f(meanT)},${_f(meanE2 / meanT)},${_f(biasShare)},${_f(priorMult)},${_f(obsMult)},"
        "${_f(_mean(list, (e) => e.priorVariance))},${_f(_mean(list, (e) => e.observationNoise))},"
        "${_f(_mean(list, (e) => e.tailNoise))},${_f(_mean(list, (e) => e.noveltyNoise))}");
    report.writeln("${entry.key.padRight(24)} ${s.n.toString().padRight(7)} ${_f(s.meanZ2, 3).padRight(8)} "
        "${_f(meanE2 / meanT, 3).padRight(11)} ${_f(biasShare, 3).padRight(12)} ${_f(priorMult, 2).padRight(9)} "
        "${_f(obsMult, 2).padRight(11)} ${_f(_mean(list, (e) => e.priorVariance), 2).padRight(8)} "
        "${_f(_mean(list, (e) => e.observationNoise), 2)}");
  }
  File("$outputDir/first_match.csv").writeAsStringSync(firstCsv.toString());
  report.writeln("Mean z² scales as 1/c when all of totalNoise is multiplied by c, so the whole-noise multiplier equals mean z².");
  report.writeln("prior× / obs-noise×: multiplier on priorVariance alone / on observation noise alone (blank = no solution in [0.01, 1000]).");
  report.writeln();

  // 5. Veterans.
  report.writeln("## 5. Veterans (event ordinal >= 20, finish >= 70%)");
  final vetCsv = StringBuffer("set,n,mean_innovation_sq_sv,model,mean_model_sv,ratio_of_means,robust_ratio,implied_sport_variance_sv\n");
  final vetSets = <String, List<_Ev>>{
    "20+ & finish>=70": veteranCell,
    "20+ & finish>=90": veteranCell.where((e) => e.finish >= 0.90).toList(),
    "20+ & finish 80-90": veteranCell.where((e) => e.finish >= 0.80 && e.finish < 0.90).toList(),
    "20+ & finish 70-80": veteranCell.where((e) => e.finish < 0.80).toList(),
    "20+ all finishes": byExperience.last,
    "10-19 & finish>=70": byExperience[4].where((e) => e.finish >= 0.70).toList(),
  };
  final models = <String, double Function(_Ev)>{
    "physical: SV(1+effDisp) + V": (e) => 1 + e.effectiveDispersion + e.ownVariance,
    "physical + baselineVar, priorV": (e) => 1 + e.effectiveDispersion + e.baselineVar + e.priorVariance,
    "full totalNoise": (e) => e.totalNoise,
  };
  report.writeln("set                   model                           n       E[e²] SV  E[model] SV  ratio   robust  implied SV×");
  for (final entry in vetSets.entries) {
    final list = entry.value;
    if (list.isEmpty) {
      continue;
    }
    final meanE2 = _mean(list, (e) => e.innovation * e.innovation) / sv;
    for (final model in models.entries) {
      final meanModel = _mean(list, model.value);
      final ratios = list.map((e) => (e.innovation / sqrt(sv * model.value(e))).abs()).sorted((a, b) => a.compareTo(b));
      final robust = pow(_quantile(ratios, 0.5) / _kNormalMedianAbs, 2).toDouble();
      // If only the SV term were wrong: E[e²] = SV'·1 + (model − 1) in SV units.
      final impliedSv = meanE2 - (meanModel - 1);
      vetCsv.writeln("${entry.key},${list.length},${_f(meanE2)},\"${model.key}\",${_f(meanModel)},${_f(meanE2 / meanModel)},"
          "${_f(robust)},${_f(impliedSv)}");
      report.writeln("${entry.key.padRight(21)} ${model.key.padRight(31)} ${list.length.toString().padRight(7)} "
          "${_f(meanE2, 3).padRight(9)} ${_f(meanModel, 3).padRight(12)} ${_f(meanE2 / meanModel, 3).padRight(7)} "
          "${_f(robust, 3).padRight(7)} ${_f(impliedSv, 3)}");
    }
  }
  File("$outputDir/veterans.csv").writeAsStringSync(vetCsv.toString());
  report.writeln("implied SV×: the sport variance, in multiples of the configured SV, that alone would make E[e²] = E[model].");
  report.writeln();

  // 6. Why V stays above 1 SV.
  final experienced = events.where((e) => e.ordinal >= 10).toList();
  report.writeln("## 6. Variance budget for events with ordinal >= 10 (n=${experienced.length}; "
      "competitors with 10+ events: ${lastEvents.length})");
  final histCsv = StringBuffer("population,bin_low_sv,bin_high_sv,count,share\n");
  void histogram(String name, List<double> values) {
    report.writeln("$name (n=${values.length}, median ${_f(_quantile(values.sorted((a, b) => a.compareTo(b)), 0.5), 2)} SV)");
    double lo = 0;
    for (int i = 0; i <= _kVarianceEdges.length; i++) {
      final hi = i < _kVarianceEdges.length ? _kVarianceEdges[i] : double.infinity;
      final count = values.where((v) => v >= lo && v < hi).length;
      final share = count / max(1, values.length);
      histCsv.writeln("$name,${_f(lo, 1)},${hi.isFinite ? _f(hi, 1) : ""},$count,${_f(share, 5)}");
      report.writeln("  ${_f(lo, 1).padLeft(5)} – ${(hi.isFinite ? _f(hi, 1) : "∞").padRight(5)} ${count.toString().padLeft(7)}  "
          "${_pct(share).padLeft(7)}  ${"#" * (share * 100).round()}");
      lo = hi;
    }
  }

  histogram("pre-match ownVariance, events with ordinal >= 10", experienced.map((e) => e.ownVariance).toList());
  histogram("posterior V after each competitor's last event (10+ events)", lastEvents.map((e) => e.posterior).toList());
  histogram("ownVariance, events with ordinal >= 20", byExperience.last.map((e) => e.ownVariance).toList());

  final budgetCsv = StringBuffer("population,component,mean_sv,median_sv,frac_positive\n");
  void budget(String name, List<_Ev> list) {
    final components = <String, double Function(_Ev)>{
      "committed V before match": (e) => e.ownVariance - e.timeVariance,
      "time drift (timeVariance)": (e) => e.timeVariance,
      "ownVariance (aged)": (e) => e.ownVariance,
      "trend injection": (e) => e.trendInjection,
      "priorVariance": (e) => e.priorVariance,
      "Kalman reduction priorV·K": (e) => e.priorVariance * e.kalmanGain,
      "shock injection": (e) => e.shock,
      "posterior V": (e) => e.posterior,
      "observation noise": (e) => e.observationNoise,
      "kalman gain": (e) => e.kalmanGain,
      "years since last event": (e) => e.timeVariance * sv / settings.skillDriftRate,
    };
    report.writeln("$name (n=${list.length})");
    report.writeln("  component                    mean SV  median SV  frac>0");
    for (final c in components.entries) {
      final values = list.map(c.value).sorted((a, b) => a.compareTo(b));
      final mean = values.sum / max(1, values.length);
      final median = _quantile(values, 0.5);
      final positive = values.where((v) => v > 1e-9).length / max(1, values.length);
      budgetCsv.writeln("$name,${c.key},${_f(mean)},${_f(median)},${_f(positive)}");
      report.writeln("  ${c.key.padRight(28)} ${_f(mean, 3).padRight(8)} ${_f(median, 3).padRight(10)} ${_pct(positive)}");
    }

    // Steady state of committed V under constant per-event additions a (before
    // the update) and s (after it) with observation noise N: the prior P solves
    // P² − (a+s)·P − (a+s)·N = 0, and the aged ownVariance is P − trend.
    final drift = _mean(list, (e) => e.timeVariance);
    final trend = _mean(list, (e) => e.trendInjection);
    final shock = _mean(list, (e) => e.shock);
    final noise = _mean(list, (e) => e.observationNoise);
    final scenarios = <String, List<double>>{
      "drift + trend + shock": [drift, trend, shock],
      "drift only": [drift, 0, 0],
      "drift + trend": [drift, trend, 0],
      "drift + shock": [drift, 0, shock],
      "trend + shock, no drift": [0, trend, shock],
    };
    report.writeln("  steady state from mean additions (drift ${_f(drift, 3)}, trend ${_f(trend, 3)}, "
        "shock ${_f(shock, 3)}, obs noise ${_f(noise, 2)} SV); observed mean ownVariance ${_f(_mean(list, (e) => e.ownVariance), 2)}");
    for (final sc in scenarios.entries) {
      final a = sc.value[0] + sc.value[1];
      final add = a + sc.value[2];
      final prior = (add + sqrt(add * add + 4 * add * noise)) / 2;
      final own = prior - sc.value[1];
      final posterior = prior * noise / (prior + noise) + sc.value[2];
      budgetCsv.writeln("$name,steady ownVariance: ${sc.key},${_f(own)},,");
      budgetCsv.writeln("$name,steady posterior: ${sc.key},${_f(posterior)},,");
      report.writeln("    ${sc.key.padRight(26)} ownVariance* ${_f(own, 2).padRight(6)} posterior* ${_f(posterior, 2)}");
    }
  }

  budget("ordinal >= 10", experienced);
  budget("ordinal >= 20", byExperience.last);
  File("$outputDir/variance_histogram.csv").writeAsStringSync(histCsv.toString());
  File("$outputDir/variance_budget.csv").writeAsStringSync(budgetCsv.toString());
  report.writeln();

  // By group, for reference.
  final groupCsv = StringBuffer("group,${_ZStats.csvColumns},$_kNoiseColumns\n");
  report.writeln("## By group");
  for (var (i, group) in groups.indexed) {
    final list = events.where((e) => e.groupIndex == i).toList();
    final s = _ZStats.of(list);
    groupCsv.writeln("\"${group.name}\",${s.toCsv()},${_noiseCsv(list)}");
    report.writeln("${group.name.padRight(16)} n=${s.n.toString().padRight(7)} mean z²=${_f(s.meanZ2, 3)} "
        "robust z²=${_f(s.robustZ2, 3)} |z|>3=${_pct(s.over3)}");
  }
  File("$outputDir/by_group.csv").writeAsStringSync(groupCsv.toString());

  File("$outputDir/summary.txt").writeAsStringSync(report.toString());
  console.print(report.toString());
  console.print("Wrote CSVs and summary.txt to $outputDir");
}

double _mean(List<_Ev> list, double Function(_Ev) f) => list.isEmpty ? double.nan : list.map(f).sum / list.length;

/// Solves mean(f(e, k)) = 1 for k in [0.01, 1000] by bisection on log k;
/// f must be decreasing in k. Returns NaN when no root is in range.
double _solveMultiplier(List<_Ev> list, double Function(_Ev, double) f) {
  double g(double k) => list.map((e) => f(e, k)).sum / list.length - 1;
  double lo = log(0.01);
  double hi = log(1000);
  if (g(exp(lo)) < 0 || g(exp(hi)) > 0) {
    return double.nan;
  }
  for (int i = 0; i < 60; i++) {
    final mid = (lo + hi) / 2;
    if (g(exp(mid)) > 0) {
      lo = mid;
    }
    else {
      hi = mid;
    }
  }
  return exp((lo + hi) / 2);
}

/// ML scale of a zero-centred Student-t with fixed ν, by EM.
double _tScaleEm(List<double> zs, double nu) {
  double s2 = zs.map((z) => z * z).sum / zs.length;
  for (int iter = 0; iter < 500; iter++) {
    double acc = 0;
    for (final z in zs) {
      acc += (nu + 1) / (nu + z * z / s2) * z * z;
    }
    final next = acc / zs.length;
    if ((next - s2).abs() < 1e-10 * s2) {
      s2 = next;
      break;
    }
    s2 = next;
  }
  return sqrt(s2);
}

double _tLogLik(List<double> zs, double nu, double scale) {
  final c = _lgamma((nu + 1) / 2) - _lgamma(nu / 2) - 0.5 * log(nu * pi) - log(scale);
  double ll = 0;
  for (final z in zs) {
    final u = z / scale;
    ll += c - (nu + 1) / 2 * log(1 + u * u / nu);
  }
  return ll;
}

/// Lanczos approximation (g = 7) of ln Γ(x) for x > 0.
double _lgamma(double x) {
  const coefficients = [
    0.99999999999980993,
    676.5203681218851,
    -1259.1392167224028,
    771.32342877765313,
    -176.61502916214059,
    12.507343278686905,
    -0.13857109526572012,
    9.9843695780195716e-6,
    1.5056327351493116e-7,
  ];
  if (x < 0.5) {
    return log(pi / sin(pi * x)) - _lgamma(1 - x);
  }
  x -= 1;
  double a = coefficients[0];
  final t = x + 7.5;
  for (int i = 1; i < 9; i++) {
    a += coefficients[i] / (x + i);
  }
  return 0.5 * log(2 * pi) + (x + 0.5) * log(t) - t + log(a);
}

/// Linear-interpolated quantile of an ascending list.
double _quantile(List<double> sorted, double p) {
  if (sorted.isEmpty) {
    return double.nan;
  }
  final pos = p * (sorted.length - 1);
  final lo = pos.floor();
  final hi = pos.ceil();
  return sorted[lo] + (sorted[hi] - sorted[lo]) * (pos - lo);
}

String _f(double v, [int digits = 4]) => v.isFinite ? v.toStringAsFixed(digits) : "";

String _pct(double v) => v.isFinite ? "${(100 * v).toStringAsFixed(2)}%" : "";
