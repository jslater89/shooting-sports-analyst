/*
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */

/// Empirical estimate of the LLR cohort intraclass correlation ρ.
///
/// Reads the stored per-event diagnostics of an LLR project. A field is the
/// set of rated events for one (rating group, match, stage) triple. Each
/// competitor's baseline residual is a_j = R_j − L_j = observedBaseline −
/// innovation. Under the model a_j = b − δ_j − ε_j, with Var(δ_j) = V_j,
/// Corr(δ_j, δ_k) = ρ, and ε_j independent with variance σ_j², so the
/// within-field sum of squares about the plain mean satisfies
///
///   E[SS] = (1 − 1/N)·Σ(V + σ²) − (ρ/N)·[(Σ√V)² − ΣV].
///
/// Pooling that moment condition across fields gives ρ̂. It is reported for
/// several σ² definitions, stratified by field maturity, size, and group,
/// with a noise-scale calibration from the most mature fields and a joint
/// (noise scale, ρ) fit. A secondary estimate sums the baseline covariance
/// the filter discards for sampled pairs with shared match history.
///
/// Launch: dart run bin/db_oneoffs.dart RHO [projectName] [minFieldSize] [outputDir] [bootstrapReps] [groupFilter]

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

const String kDefaultLlrProjectName = "L2s Main LLR";
const String kDefaultRhoOutputDir = "research/llr-rho";
const int kDefaultRhoMinFieldSize = 5;
const int kDefaultRhoBootstrapReps = 1000;
const int kStratumBootstrapReps = 300;
const int kMaxPairsPerField = 200;

/// Mean ownVariance bucket edges, in sport-variance units.
const List<double> kVarianceBucketEdges = [1.0, 3.0, 10.0];
const List<String> kVarianceBucketLabels = ["V<1", "1<=V<3", "3<=V<10", "V>=10"];
const List<int> kFieldSizeEdges = [10, 30, 100];
const List<String> kFieldSizeLabels = ["5-9", "10-29", "30-99", "100+"];

class LlrRhoEstimateCommand extends DbOneoffCommand {
  LlrRhoEstimateCommand(AnalystDatabase db) : super(db);

  @override
  final String key = "RHO";

  @override
  final String title = "LLR Intraclass Correlation Estimate";

  @override
  String? get description =>
      "Estimate the LLR cohort correlation ρ from within-field residual scatter in stored rating events.";

  @override
  List<MenuArgument> get arguments => [
        StringMenuArgument(label: "Project name", defaultValue: kDefaultLlrProjectName),
        IntMenuArgument(label: "Minimum field size", defaultValue: kDefaultRhoMinFieldSize),
        StringMenuArgument(label: "Output directory", defaultValue: kDefaultRhoOutputDir),
        IntMenuArgument(label: "Bootstrap replicates", defaultValue: kDefaultRhoBootstrapReps),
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

    int pickInt(int i, int fallback) {
      if (arguments.length <= i) {
        return fallback;
      }
      return arguments[i].value as int;
    }

    await _run(
      db,
      console,
      projectName: pickString(0, kDefaultLlrProjectName),
      minFieldSize: max(3, pickInt(1, kDefaultRhoMinFieldSize)),
      outputDir: pickString(2, kDefaultRhoOutputDir),
      bootstrapReps: max(50, pickInt(3, kDefaultRhoBootstrapReps)),
      groupFilter: pickString(4, ""),
    );
  }
}

/// One competitor's diagnostics for one rating event, in log units.
class _Obs {
  final int historyIndex;
  final int position;
  final int fieldId;

  /// Baseline residual a = R − L.
  final double residual;

  /// Aged prior variance (ownVariance).
  final double variance;

  /// Trend-inflated prior variance actually used by the filter (priorVariance).
  final double priorVariance;

  /// σ² variants: physical, full, idiosyncratic, full with uncertainty-unscaled dispersion.
  final List<double> noise;

  final double kalmanGain;

  /// K·√Var(B₋ᵢ), the loading on the shared baseline error.
  final double baselineLoading;
  final double ownVarianceSv;
  final double fieldMaturity;

  _Obs({
    required this.historyIndex,
    required this.position,
    required this.fieldId,
    required this.residual,
    required this.variance,
    required this.priorVariance,
    required this.noise,
    required this.kalmanGain,
    required this.baselineLoading,
    required this.ownVarianceSv,
    required this.fieldMaturity,
  });
}

/// Per-field sufficient statistics for the moment estimator.
class _Field {
  final int fieldId;
  final int groupIndex;
  final int n;
  final double ss;

  /// (N − 1)·(1.4826·MAD)², a tail-robust stand-in for [ss].
  final double robustSs;
  final double sumV;
  final double sumSqrtV;
  final double sumVp;
  final double sumSqrtVp;
  final List<double> sumNoise;
  final double meanOwnVarianceSv;
  final double maturity;

  _Field({
    required this.fieldId,
    required this.groupIndex,
    required this.n,
    required this.ss,
    required this.robustSs,
    required this.sumV,
    required this.sumSqrtV,
    required this.sumVp,
    required this.sumSqrtVp,
    required this.sumNoise,
    required this.meanOwnVarianceSv,
    required this.maturity,
  });

  double sumVFor(_Variant v) => v.usePriorVariance ? sumVp : sumV;
  double sumSqrtVFor(_Variant v) => v.usePriorVariance ? sumSqrtVp : sumSqrtV;

  /// ρ = 0 expectation of SS with noise scaled by [c].
  double expectedAtZero(_Variant v, double c) => (1 - 1 / n) * (sumVFor(v) + c * sumNoise[v.noiseIndex]);

  /// Numerator contribution: expected-at-zero minus observed SS.
  double numerator(_Variant v, double c) => expectedAtZero(v, c) - observedSs(v);

  double observedSs(_Variant v) => v.robust ? robustSs : ss;

  /// Denominator contribution: (1/N)·[(Σ√V)² − ΣV].
  double denominator(_Variant v) {
    final s = sumSqrtVFor(v);
    return (s * s - sumVFor(v)) / n;
  }
}

class _Variant {
  final String name;
  final int noiseIndex;
  final bool usePriorVariance;
  final bool robust;

  const _Variant(this.name, this.noiseIndex, this.usePriorVariance, {this.robust = false});
}

const _kNoisePhysical = 0;
const _kNoiseFull = 1;
const _kNoiseIdiosyncratic = 2;
const _kNoiseRawDispersion = 3;

const _physical = _Variant("physical", _kNoisePhysical, false);
const _full = _Variant("full", _kNoiseFull, false);
const _idiosyncratic = _Variant("idiosyncratic", _kNoiseIdiosyncratic, false);
const _rawDispersion = _Variant("full/rawDispersion", _kNoiseRawDispersion, false);
const _physicalPrior = _Variant("physical/priorVariance", _kNoisePhysical, true);
const _fullPrior = _Variant("full/priorVariance", _kNoiseFull, true);
const _physicalRobust = _Variant("physical/robustMAD", _kNoisePhysical, false, robust: true);
const _fullRobust = _Variant("full/robustMAD", _kNoiseFull, false, robust: true);

class _Estimate {
  final String variant;
  final String stratification;
  final String bucket;
  final double noiseScale;
  final int fields;
  final int competitors;
  final double meanN;
  final double meanVarianceSv;
  final double meanMaturity;
  final double rho;
  final double ciLow;
  final double ciHigh;
  final double fieldMedian;
  final double fieldQ1;
  final double fieldQ3;
  final double ssRatio;
  final double defaultRhoShare;

  _Estimate({
    required this.variant,
    required this.stratification,
    required this.bucket,
    required this.noiseScale,
    required this.fields,
    required this.competitors,
    required this.meanN,
    required this.meanVarianceSv,
    required this.meanMaturity,
    required this.rho,
    required this.ciLow,
    required this.ciHigh,
    required this.fieldMedian,
    required this.fieldQ1,
    required this.fieldQ3,
    required this.ssRatio,
    required this.defaultRhoShare,
  });

  static const csvHeader =
      "variant,stratification,bucket,noise_scale,fields,competitors,mean_n,mean_v_sv,mean_maturity,"
      "rho_hat,ci_low,ci_high,field_median,field_q1,field_q3,ss_ratio_at_rho0,default_rho_share";

  String toCsv() => [
        variant,
        stratification,
        bucket,
        _f(noiseScale),
        fields,
        competitors,
        _f(meanN),
        _f(meanVarianceSv),
        _f(meanMaturity),
        _f(rho),
        _f(ciLow),
        _f(ciHigh),
        _f(fieldMedian),
        _f(fieldQ1),
        _f(fieldQ3),
        _f(ssRatio),
        _f(defaultRhoShare),
      ].join(",");
}

String _f(double v, [int digits = 4]) => v.isFinite ? v.toStringAsFixed(digits) : "";

Future<void> _run(
  AnalystDatabase db,
  Console console, {
  required String projectName,
  required int minFieldSize,
  required String outputDir,
  required int bootstrapReps,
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
  final defaultRho = settings.intraclassCorrelation;
  final kappa = settings.predictionBehavioralDispersionKappa;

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

  console.print("Project: $projectName");
  console.print("sportVariance=${settings.sportVariance} intraclassCorrelation=$defaultRho "
      "scaleFactor=${settings.scaleFactor} scaleOffset=${settings.scaleOffset} byStage=${settings.byStage}");
  console.print("predictionSportVariance=${settings.predictionSportVariance} kappa=$kappa "
      "pairwiseBlendWeight=${settings.pairwiseBlendWeight} noveltyVariance=${settings.noveltyVariance}");
  console.print("Groups: ${groups.map((g) => g.name).join(", ")}");

  // Load events into per-rating histories and per-field lists.
  final histories = <List<_Obs>>[];
  final fieldIds = <String, int>{};
  final fieldGroup = <int>[];
  final fieldObs = <List<_Obs>>[];
  int skippedNonRating = 0;
  int skippedNoDiagnostics = 0;
  int duplicateEntries = 0;
  int totalEvents = 0;
  double sumZSquared = 0;
  int bigZ = 0;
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
      if (ratingIndex > 0 && ratingIndex % 5000 == 0) {
        final elapsed = DateTime.now().difference(loadStart).inSeconds;
        console.print("  ${group.name}: $ratingIndex/${ratings.length} ratings, $totalEvents events, ${elapsed}s");
      }
      final events = rating.events.filter().sortByDateAndStageNumber().findAllSync();
      final history = <_Obs>[];
      final historyIndex = histories.length;
      for (final event in events) {
        if (event.nonRatingResultReason != null) {
          skippedNonRating++;
          continue;
        }
        double? innovation;
        double? observedBaseline;
        double? ownVariance;
        double? priorVariance;
        double? effectiveDispersion;
        double? ownDispersion;
        double? zScore;
        double tailNoise = 0;
        double noveltyNoise = 0;
        double weakField = 0;
        double? fieldMaturity;
        double? kalmanGain;
        double? globalBaselineNoise;
        for (final element in event.infoData) {
          switch (element.name) {
            case "innovation":
              innovation = element.doubleValue;
            case "observedBaseline":
              observedBaseline = element.doubleValue;
            case "ownVariance":
              ownVariance = element.doubleValue;
            case "priorVariance":
              priorVariance = element.doubleValue;
            case "effectiveDispersion":
              effectiveDispersion = element.doubleValue;
            case "ownDispersion":
              ownDispersion = element.doubleValue;
            case "innovationZScore":
              zScore = element.doubleValue;
            case "tailNoise":
              tailNoise = element.doubleValue ?? 0;
            case "noveltyNoise":
              noveltyNoise = element.doubleValue ?? 0;
            case "weakField":
              weakField = element.doubleValue ?? 0;
            case "fieldMaturity":
              fieldMaturity = element.doubleValue;
            case "kalmanGain":
              kalmanGain = element.doubleValue;
            case "globalBaselineNoise":
              globalBaselineNoise = element.doubleValue;
          }
        }
        if (innovation == null ||
            observedBaseline == null ||
            ownVariance == null ||
            effectiveDispersion == null ||
            kalmanGain == null ||
            globalBaselineNoise == null ||
            fieldMaturity == null) {
          skippedNoDiagnostics++;
          continue;
        }
        totalEvents++;
        if (zScore != null) {
          sumZSquared += zScore * zScore;
          if (zScore.abs() > 3) {
            bigZ++;
          }
        }

        final key = "${group.uuid}|${event.matchId}|${event.stageNumber}";
        var fieldId = fieldIds[key];
        if (fieldId == null) {
          fieldId = fieldObs.length;
          fieldIds[key] = fieldId;
          fieldObs.add([]);
          fieldGroup.add(groupIndex);
        }

        final physical = sv * (1 + effectiveDispersion);
        final structural = sv * (tailNoise + noveltyNoise + weakField);
        final obs = _Obs(
          historyIndex: historyIndex,
          position: history.length,
          fieldId: fieldId,
          residual: observedBaseline - innovation,
          variance: ownVariance * sv,
          priorVariance: (priorVariance ?? ownVariance) * sv,
          noise: [
            physical,
            physical + structural,
            settings.predictionSportVariance + kappa * sv * effectiveDispersion,
            sv * (1 + (ownDispersion ?? effectiveDispersion)) + structural,
          ],
          kalmanGain: kalmanGain,
          baselineLoading: kalmanGain * sqrt(max(0.0, globalBaselineNoise * sv)),
          ownVarianceSv: ownVariance,
          fieldMaturity: fieldMaturity,
        );
        history.add(obs);
        fieldObs[fieldId].add(obs);
      }
      histories.add(history);
    }
  }

  console.print("Loaded $totalEvents events into ${fieldObs.length} fields from ${histories.length} ratings "
      "(${DateTime.now().difference(loadStart).inSeconds}s). Skipped $skippedNonRating non-rating, "
      "$skippedNoDiagnostics without diagnostics.");
  console.print("Filter innovation calibration: mean z² = ${_f(sumZSquared / max(1, totalEvents))}, "
      "|z| > 3 in ${_f(100 * bigZ / max(1, totalEvents), 2)}% of events.");

  // Field summaries.
  final fields = <_Field>[];
  for (var (fieldId, obsList) in fieldObs.indexed) {
    final seen = <int>{};
    final unique = <_Obs>[];
    for (final o in obsList) {
      if (seen.add(o.historyIndex)) {
        unique.add(o);
      }
      else {
        duplicateEntries++;
      }
    }
    if (unique.length < minFieldSize) {
      continue;
    }
    final n = unique.length;
    final meanA = unique.map((o) => o.residual).sum / n;
    double ss = 0;
    for (final o in unique) {
      ss += (o.residual - meanA) * (o.residual - meanA);
    }
    final residuals = unique.map((o) => o.residual).sorted((a, b) => a.compareTo(b));
    final medianA = _quantile(residuals, 0.5);
    final deviations = residuals.map((r) => (r - medianA).abs()).sorted((a, b) => a.compareTo(b));
    final madSigma = 1.4826 * _quantile(deviations, 0.5);
    fields.add(_Field(
      fieldId: fieldId,
      groupIndex: fieldGroup[fieldId],
      n: n,
      ss: ss,
      robustSs: (n - 1) * madSigma * madSigma,
      sumV: unique.map((o) => o.variance).sum,
      sumSqrtV: unique.map((o) => sqrt(o.variance)).sum,
      sumVp: unique.map((o) => o.priorVariance).sum,
      sumSqrtVp: unique.map((o) => sqrt(o.priorVariance)).sum,
      sumNoise: List.generate(4, (i) => unique.map((o) => o.noise[i]).sum),
      meanOwnVarianceSv: unique.map((o) => o.ownVarianceSv).sum / n,
      maturity: unique.first.fieldMaturity,
    ));
  }
  console.print("${fields.length} fields with N >= $minFieldSize ($duplicateEntries duplicate entries dropped).");
  if (fields.isEmpty) {
    return;
  }

  final rng = Random(20261103);

  // Bucketing.
  int varianceBucket(_Field f) {
    for (var (i, edge) in kVarianceBucketEdges.indexed) {
      if (f.meanOwnVarianceSv < edge) {
        return i;
      }
    }
    return kVarianceBucketEdges.length;
  }

  int sizeBucket(_Field f) {
    for (var (i, edge) in kFieldSizeEdges.indexed) {
      if (f.n < edge) {
        return i;
      }
    }
    return kFieldSizeEdges.length;
  }

  // Rank-based maturity quartiles: fieldMaturity saturates at 1, so value
  // cut points collapse. Ties sort by descending V, so the top quartile is
  // the most mature by both measures.
  final maturityOrder = fields.indexed.toList()
    ..sort((a, b) {
      final c = a.$2.maturity.compareTo(b.$2.maturity);
      if (c != 0) {
        return c;
      }
      return b.$2.meanOwnVarianceSv.compareTo(a.$2.meanOwnVarianceSv);
    });
  final maturityQuartile = List.filled(fields.length, 0);
  for (var (rank, entry) in maturityOrder.indexed) {
    maturityQuartile[entry.$1] = min(3, rank * 4 ~/ fields.length);
  }
  final maturityLabels = List.generate(4, (q) {
    final members = maturityOrder.where((e) => maturityQuartile[e.$1] == q).map((e) => e.$2.maturity).toList();
    return "Q${q + 1} [${_f(members.first, 3)},${_f(members.last, 3)}]";
  });

  final byVariance = List.generate(kVarianceBucketLabels.length, (_) => <_Field>[]);
  final byMaturity = List.generate(4, (_) => <_Field>[]);
  final bySize = List.generate(kFieldSizeLabels.length, (_) => <_Field>[]);
  final byGroup = List.generate(groups.length, (_) => <_Field>[]);
  for (var (i, f) in fields.indexed) {
    byVariance[varianceBucket(f)].add(f);
    byMaturity[maturityQuartile[i]].add(f);
    bySize[sizeBucket(f)].add(f);
    byGroup[f.groupIndex].add(f);
  }

  _Estimate estimate(List<_Field> set, _Variant v, String strat, String bucket, double c, int reps) {
    final nums = set.map((f) => f.numerator(v, c)).toList();
    final dens = set.map((f) => f.denominator(v)).toList();
    final numSum = nums.sum;
    final denSum = dens.sum;
    final rho = denSum > 0 ? numSum / denSum : double.nan;
    final boot = <double>[];
    if (set.length >= 10) {
      for (int r = 0; r < reps; r++) {
        double bn = 0;
        double bd = 0;
        for (int k = 0; k < set.length; k++) {
          final idx = rng.nextInt(set.length);
          bn += nums[idx];
          bd += dens[idx];
        }
        if (bd > 0) {
          boot.add(bn / bd);
        }
      }
      boot.sort();
    }
    final perField = <double>[];
    for (int k = 0; k < set.length; k++) {
      if (dens[k] > 0) {
        perField.add(nums[k] / dens[k]);
      }
    }
    perField.sort();
    final expectedZero = set.map((f) => f.expectedAtZero(v, c)).sum;
    return _Estimate(
      variant: v.name,
      stratification: strat,
      bucket: bucket,
      noiseScale: c,
      fields: set.length,
      competitors: set.map((f) => f.n).sum,
      meanN: set.isEmpty ? double.nan : set.map((f) => f.n).sum / set.length,
      meanVarianceSv: set.isEmpty ? double.nan : set.map((f) => f.meanOwnVarianceSv).sum / set.length,
      meanMaturity: set.isEmpty ? double.nan : set.map((f) => f.maturity).sum / set.length,
      rho: rho,
      ciLow: _quantile(boot, 0.025),
      ciHigh: _quantile(boot, 0.975),
      fieldMedian: _quantile(perField, 0.5),
      fieldQ1: _quantile(perField, 0.25),
      fieldQ3: _quantile(perField, 0.75),
      ssRatio: expectedZero > 0 ? set.map((f) => f.observedSs(v)).sum / expectedZero : double.nan,
      defaultRhoShare: expectedZero > 0 ? defaultRho * denSum / expectedZero : double.nan,
    );
  }

  final pooledRows = <_Estimate>[];
  final stratRows = <_Estimate>[];
  final calibrationRows = <String>[];
  final jointRows = <String>[];

  console.print("Computing pooled estimates...");
  for (final v in [_physical, _full, _idiosyncratic, _rawDispersion, _physicalPrior, _fullPrior, _physicalRobust, _fullRobust]) {
    pooledRows.add(estimate(fields, v, "pooled", "all", 1.0, bootstrapReps));
  }

  void stratify(_Variant v, double c, String suffix) {
    for (var (i, set) in byVariance.indexed) {
      stratRows.add(estimate(set, v, "mean_own_variance$suffix", kVarianceBucketLabels[i], c, kStratumBootstrapReps));
    }
    for (var (i, set) in byMaturity.indexed) {
      stratRows.add(estimate(set, v, "field_maturity$suffix", maturityLabels[i], c, kStratumBootstrapReps));
    }
    for (var (i, set) in bySize.indexed) {
      stratRows.add(estimate(set, v, "field_size$suffix", kFieldSizeLabels[i], c, kStratumBootstrapReps));
    }
    for (var (i, set) in byGroup.indexed) {
      stratRows.add(estimate(set, v, "rating_group$suffix", groups[i].name, c, kStratumBootstrapReps));
    }
  }

  console.print("Computing stratified estimates...");
  for (final v in [_physical, _full, _idiosyncratic, _rawDispersion, _physicalRobust, _fullRobust]) {
    stratify(v, 1.0, "");
  }

  // Noise-scale calibration from the most mature fields: the lowest
  // non-empty mean-V bucket (V < 1 SV when the project has any).
  final calibrationBucket = byVariance.indexWhere((set) => set.isNotEmpty);
  final mature = byVariance[calibrationBucket];
  for (final v in [_physical, _full, _idiosyncratic, _rawDispersion, _physicalRobust, _fullRobust]) {
    if (mature.isEmpty) {
      break;
    }
    final ss = mature.map((f) => f.observedSs(v)).sum;
    final vTerm = mature.map((f) => (1 - 1 / f.n) * f.sumVFor(v)).sum;
    final sTerm = mature.map((f) => (1 - 1 / f.n) * f.sumNoise[v.noiseIndex]).sum;
    final den = mature.map((f) => f.denominator(v)).sum;
    // Brief's literal ratio: SS over the whole ρ = 0 expectation.
    final totalRatio = ss / (vTerm + sTerm);
    // Noise-only scale, assuming the ρ term is negligible in this bucket.
    final noiseScale = (ss - vTerm) / sTerm;
    // Same, if ρ were the configured default.
    final noiseScaleAtDefault = (ss - vTerm + defaultRho * den) / sTerm;
    calibrationRows.add([
      v.name,
      kVarianceBucketLabels[calibrationBucket],
      mature.length,
      _f(ss),
      _f(vTerm),
      _f(sTerm),
      _f(den),
      _f(totalRatio),
      _f(noiseScale),
      _f(noiseScaleAtDefault),
      _f(defaultRho * den / (vTerm + sTerm)),
    ].join(","));
    stratify(v, noiseScale, "_calibrated");
  }

  // Joint weighted least-squares fit of (noise scale c, ρ):
  //   SS − (1 − 1/N)ΣV = c·(1 − 1/N)Σσ² − ρ·d, weights (N − 1)/T².
  (double, double) jointFit(List<_Field> set, _Variant v) {
    double sxx = 0, sxz = 0, szz = 0, sxy = 0, szy = 0;
    for (final f in set) {
      final t = f.sumVFor(v) + f.sumNoise[v.noiseIndex];
      final w = (f.n - 1) / (t * t);
      final y = f.observedSs(v) - (1 - 1 / f.n) * f.sumVFor(v);
      final x = (1 - 1 / f.n) * f.sumNoise[v.noiseIndex];
      final z = -f.denominator(v);
      sxx += w * x * x;
      sxz += w * x * z;
      szz += w * z * z;
      sxy += w * x * y;
      szy += w * z * y;
    }
    final det = sxx * szz - sxz * sxz;
    if (det == 0) {
      return (double.nan, double.nan);
    }
    return ((sxy * szz - szy * sxz) / det, (sxx * szy - sxz * sxy) / det);
  }

  console.print("Computing joint fits...");
  for (final v in [_physical, _full, _idiosyncratic, _rawDispersion, _physicalRobust, _fullRobust]) {
    final strata = <(String, List<_Field>)>[
      ("all", fields),
      for (var (i, set) in byVariance.indexed) (kVarianceBucketLabels[i], set),
      for (var (i, set) in bySize.indexed) ("N ${kFieldSizeLabels[i]}", set),
    ];
    for (final (label, set) in strata) {
      if (set.length < 20) {
        continue;
      }
      final (c, rho) = jointFit(set, v);
      final bootC = <double>[];
      final bootRho = <double>[];
      for (int r = 0; r < kStratumBootstrapReps; r++) {
        final sample = List.generate(set.length, (_) => set[rng.nextInt(set.length)]);
        final (bc, br) = jointFit(sample, v);
        if (bc.isFinite && br.isFinite) {
          bootC.add(bc);
          bootRho.add(br);
        }
      }
      bootC.sort();
      bootRho.sort();
      jointRows.add([
        v.name,
        label,
        set.length,
        _f(c),
        _f(_quantile(bootC, 0.025)),
        _f(_quantile(bootC, 0.975)),
        _f(rho),
        _f(_quantile(bootRho, 0.025)),
        _f(_quantile(bootRho, 0.975)),
      ].join(","));
    }
  }

  // Secondary: filter-implied pairwise correlation from shared history.
  console.print("Computing filter-implied pair correlations...");
  final positionMaps = List<Map<int, int>?>.filled(histories.length, null);
  Map<int, int> positionsFor(int historyIndex) {
    return positionMaps[historyIndex] ??= {
      for (final o in histories[historyIndex]) o.fieldId: o.position,
    };
  }

  final cumulativeLogDecay = List.generate(histories.length, (h) {
    final out = List.filled(histories[h].length + 1, 0.0);
    for (var (i, o) in histories[h].indexed) {
      out[i + 1] = out[i] + log(max(1e-12, 1 - o.kalmanGain));
    }
    return out;
  });

  final pairStats = List.generate(kVarianceBucketLabels.length + 1, (_) => _PairStats());
  for (var (fi, f) in fields.indexed) {
    if (fi > 0 && fi % 5000 == 0) {
      console.print("  pairs: $fi/${fields.length} fields");
    }
    final seen = <int>{};
    final obsList = fieldObs[f.fieldId].where((o) => seen.add(o.historyIndex)).toList();
    final n = obsList.length;
    final pairs = <(int, int)>[];
    if (n * (n - 1) ~/ 2 <= kMaxPairsPerField) {
      for (int i = 0; i < n; i++) {
        for (int j = i + 1; j < n; j++) {
          pairs.add((i, j));
        }
      }
    }
    else {
      while (pairs.length < kMaxPairsPerField) {
        final i = rng.nextInt(n);
        final j = rng.nextInt(n);
        if (i != j) {
          pairs.add((i, j));
        }
      }
    }
    final bucket = varianceBucket(f);
    for (final (i, j) in pairs) {
      var oi = obsList[i];
      var oj = obsList[j];
      if (oi.position > oj.position) {
        (oi, oj) = (oj, oi);
      }
      final histI = histories[oi.historyIndex];
      final mapJ = positionsFor(oj.historyIndex);
      final decayI = cumulativeLogDecay[oi.historyIndex];
      final decayJ = cumulativeLogDecay[oj.historyIndex];
      final histJ = histories[oj.historyIndex];
      double raw = 0;
      double decayed = 0;
      int shared = 0;
      for (int t = 0; t < oi.position; t++) {
        final pj = mapJ[histI[t].fieldId];
        if (pj == null || pj >= oj.position) {
          continue;
        }
        shared++;
        final c = histI[t].baselineLoading * histJ[pj].baselineLoading;
        raw += c;
        decayed += c *
            exp((decayI[oi.position] - decayI[t + 1]) + (decayJ[oj.position] - decayJ[pj + 1]));
      }
      final scale = sqrt(oi.variance * oj.variance);
      if (scale <= 0) {
        continue;
      }
      for (final stats in [pairStats[bucket], pairStats.last]) {
        stats.add(raw / scale, decayed / scale, raw, decayed, scale, shared);
      }
    }
  }

  // Output.
  Directory(outputDir).createSync(recursive: true);
  File("$outputDir/pooled.csv").writeAsStringSync(
      "${_Estimate.csvHeader}\n${pooledRows.map((r) => r.toCsv()).join("\n")}\n");
  File("$outputDir/stratified.csv").writeAsStringSync(
      "${_Estimate.csvHeader}\n${stratRows.map((r) => r.toCsv()).join("\n")}\n");
  File("$outputDir/calibration.csv").writeAsStringSync(
      "variant,bucket,mature_fields,sum_ss,v_term,noise_term,rho_denominator,total_ratio,noise_scale_rho0,"
      "noise_scale_at_default_rho,default_rho_share\n${calibrationRows.join("\n")}\n");
  File("$outputDir/joint_fit.csv").writeAsStringSync(
      "variant,stratum,fields,noise_scale,c_ci_low,c_ci_high,rho_hat,rho_ci_low,rho_ci_high\n"
      "${jointRows.join("\n")}\n");
  final pairLabels = [...kVarianceBucketLabels, "all"];
  File("$outputDir/implied_correlation.csv").writeAsStringSync(
      "${_PairStats.csvHeader}\n"
      "${pairStats.indexed.map((e) => e.$2.toCsv(pairLabels[e.$1])).join("\n")}\n");

  final buf = StringBuffer();
  buf.writeln("");
  buf.writeln("LLR ρ estimate — $projectName, ${fields.length} fields (N >= $minFieldSize), "
      "${fields.map((f) => f.n).sum} competitor-events");
  buf.writeln("Configured ρ = $defaultRho, sportVariance = $sv");
  // E[SS] = (1 − 1/N)·[(1 − ρ)ΣV + Σσ²] + ρ·N·Var(√V): only the V-heterogeneity
  // term separates ρ from a mis-scaled V.
  final heterogeneity = fields.map((f) => f.sumV - f.sumSqrtV * f.sumSqrtV / f.n).sum;
  final vTermAll = fields.map((f) => (1 - 1 / f.n) * f.sumV).sum;
  buf.writeln("V heterogeneity: Σ N·Var(√V) / Σ (1 − 1/N)ΣV = ${_f(heterogeneity / vTermAll)}");
  buf.writeln("");
  buf.writeln("Pooled (variant: rho_hat [95% CI], per-field median [IQR], SS/E0):");
  for (final r in pooledRows) {
    buf.writeln("  ${r.variant.padRight(24)} ${_f(r.rho, 3)} [${_f(r.ciLow, 3)}, ${_f(r.ciHigh, 3)}]  "
        "median ${_f(r.fieldMedian, 3)} [${_f(r.fieldQ1, 3)}, ${_f(r.fieldQ3, 3)}]  SS/E0 ${_f(r.ssRatio, 3)}");
  }
  buf.writeln("");
  buf.writeln("Stratified (variant / stratification / bucket: fields, meanV, rho_hat [CI], SS/E0):");
  for (final r in stratRows) {
    buf.writeln("  ${r.variant} / ${r.stratification} / ${r.bucket}: ${r.fields}, "
        "${_f(r.meanVarianceSv, 2)}, ${_f(r.rho, 3)} [${_f(r.ciLow, 3)}, ${_f(r.ciHigh, 3)}], ${_f(r.ssRatio, 3)}");
  }
  buf.writeln("");
  buf.writeln("Calibration (lowest non-empty mean-V bucket):");
  buf.writeln("  variant,bucket,mature_fields,sum_ss,v_term,noise_term,rho_denominator,total_ratio,noise_scale_rho0,"
      "noise_scale_at_default_rho,default_rho_share");
  for (final row in calibrationRows) {
    buf.writeln("  $row");
  }
  buf.writeln("");
  buf.writeln("Joint (c, ρ) fit:");
  buf.writeln("  variant,stratum,fields,c,c_lo,c_hi,rho,rho_lo,rho_hi");
  for (final row in jointRows) {
    buf.writeln("  $row");
  }
  buf.writeln("");
  buf.writeln("Filter-implied pair correlation:");
  buf.writeln("  ${_PairStats.csvHeader}");
  for (var (i, stats) in pairStats.indexed) {
    buf.writeln("  ${stats.toCsv(pairLabels[i])}");
  }
  buf.writeln("");
  buf.writeln("Wrote CSVs to $outputDir");
  console.print(buf.toString());
}

class _PairStats {
  final List<double> raw = [];
  final List<double> decayed = [];
  double rawCovSum = 0;
  double decayedCovSum = 0;
  double scaleSum = 0;
  int withShared = 0;
  int sharedMatches = 0;

  void add(double rawCorr, double decayedCorr, double rawCov, double decayedCov, double scale, int shared) {
    raw.add(rawCorr);
    decayed.add(decayedCorr);
    rawCovSum += rawCov;
    decayedCovSum += decayedCov;
    scaleSum += scale;
    sharedMatches += shared;
    if (shared > 0) {
      withShared++;
    }
  }

  static const csvHeader =
      "bucket,pairs,frac_with_shared_history,mean_shared_matches,"
      "raw_mean,raw_ratio,raw_median,raw_q1,raw_q3,raw_p90,"
      "decayed_mean,decayed_ratio,decayed_median,decayed_q1,decayed_q3,decayed_p90";

  String toCsv(String label) {
    final r = raw.sorted((a, b) => a.compareTo(b));
    final d = decayed.sorted((a, b) => a.compareTo(b));
    final n = r.length;
    return [
      label,
      n,
      _f(n == 0 ? double.nan : withShared / n),
      _f(n == 0 ? double.nan : sharedMatches / n, 2),
      _f(n == 0 ? double.nan : r.sum / n),
      _f(scaleSum > 0 ? rawCovSum / scaleSum : double.nan),
      _f(_quantile(r, 0.5)),
      _f(_quantile(r, 0.25)),
      _f(_quantile(r, 0.75)),
      _f(_quantile(r, 0.9)),
      _f(n == 0 ? double.nan : d.sum / n),
      _f(scaleSum > 0 ? decayedCovSum / scaleSum : double.nan),
      _f(_quantile(d, 0.5)),
      _f(_quantile(d, 0.25)),
      _f(_quantile(d, 0.75)),
      _f(_quantile(d, 0.9)),
    ].join(",");
  }
}

/// Linear-interpolated quantile of an already-sorted list.
double _quantile(List<double> sorted, double q) {
  if (sorted.isEmpty) {
    return double.nan;
  }
  final pos = q * (sorted.length - 1);
  final lo = pos.floor();
  final hi = pos.ceil();
  return sorted[lo] + (sorted[hi] - sorted[lo]) * (pos - lo);
}
