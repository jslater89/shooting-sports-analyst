/*
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */

/// Pairwise, scale-free test of the LLR cohort correlation ρ.
///
/// A field is the set of rated events for one (rating group, match, stage)
/// triple. Each competitor's baseline residual is a_j = observedBaseline −
/// innovation, and u_j = a_j − ā is the residual centred within the field.
/// For competitors i ≠ j in one field,
///
///   E[u_i·u_j] = Cov(δ_i, δ_j) + α_i + α_j + const,
///
/// where δ is the prior rating error and α_i collects the centring terms
/// −(V_i + σ_i² + Σ_k Cov(δ_i, δ_k))/N. Those additive terms carry any error
/// in the scale of V and σ², so the command fits u_i·u_j with either a field
/// fixed effect (the plain within-field contrast) or a competitor-in-field
/// fixed effect that absorbs α_i exactly. Only the pairwise Cov(δ_i, δ_j)
/// term identifies the slopes, on:
///
/// - C_ij, the baseline covariance the filter discards after shared matches,
///   decayed by (1 − K) over each competitor's later updates (slope 1 means
///   it is real at the size the filter implies);
/// - √(V_i V_j) split by shared history, by number of shared matches, and by
///   whether the two competitors list the same state, giving implied ρ per
///   kind of pair.
///
/// ρ itself is a per-field random slope of residual on √V with mean zero, so
/// a systematic slope β (a V-dependent rating bias) adds β² to the
/// competitor-FE coefficients on √(V_i V_j). The debiased responses remove
/// β, estimated within (mean-V bucket × field-size bucket) cells, first.
///
/// Intervals come from resampling matches, so overlapping LO, CO, and LO/CO
/// fields move together.
///
/// Launch: dart run bin/db_oneoffs.dart RHOP [projectName] [minFieldSize] [outputDir] [bootstrapReps] [groupFilter] [maxNodesPerField] [pairDumpPath]

import "dart:io";
import "dart:math";
import "dart:typed_data";

import "package:collection/collection.dart";
import "package:isar_community/isar.dart";
import "package:dart_console/dart_console.dart";
import "package:shooting_sports_analyst/console/repl.dart";
import "package:shooting_sports_analyst/data/database/analyst_database.dart";
import "package:shooting_sports_analyst/data/database/match/rating_project_database.dart";
import "package:shooting_sports_analyst/data/database/schema/ratings/db_rating_event.dart";
import "package:shooting_sports_analyst/data/ranking/raters/latentlog/latent_log_rater.dart";

import "base.dart";

const String _kDefaultProjectName = "L2s Main LLR";
const String _kDefaultOutputDir = "research/llr-rho-pairs";
const int _kDefaultMinFieldSize = 10;
const int _kDefaultBootstrapReps = 1000;
const int _kStratumBootstrapReps = 300;

/// 25 competitors give 300 pairs. Sampling competitors rather than pairs keeps
/// each field's pair graph complete, so the competitor fixed effect has a
/// closed form.
const int _kDefaultMaxNodes = 25;

/// Residuals are winsorized at the field median ± this many robust SDs.
const double _kWinsorSds = 3.0;

const List<double> _kVarianceBucketEdges = [1.0, 3.0, 10.0];
const List<String> _kVarianceBucketLabels = ["V<1", "1<=V<3", "3<=V<10", "V>=10"];
const List<int> _kFieldSizeEdges = [30, 100];
const List<String> _kFieldSizeLabels = ["10-29", "30-99", "100+"];

class LlrRhoPairsCommand extends DbOneoffCommand {
  LlrRhoPairsCommand(AnalystDatabase db) : super(db);

  @override
  final String key = "RHOP";

  @override
  final String title = "LLR ρ Pairwise Covariance Test";

  @override
  String? get description =>
      "Test the LLR cohort correlation ρ from within-field pair products of residuals, independent of V scale.";

  @override
  List<MenuArgument> get arguments => [
        StringMenuArgument(label: "Project name", defaultValue: _kDefaultProjectName),
        IntMenuArgument(label: "Minimum field size", defaultValue: _kDefaultMinFieldSize),
        StringMenuArgument(label: "Output directory", defaultValue: _kDefaultOutputDir),
        IntMenuArgument(label: "Bootstrap replicates", defaultValue: _kDefaultBootstrapReps),
        StringMenuArgument(
          label: "Group filter (uuid or name substring, empty = all)",
          defaultValue: "",
        ),
        IntMenuArgument(label: "Max competitors sampled per field", defaultValue: _kDefaultMaxNodes),
        StringMenuArgument(label: "Pair dump CSV path (empty = none)", defaultValue: ""),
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
      projectName: pickString(0, _kDefaultProjectName),
      minFieldSize: max(5, pickInt(1, _kDefaultMinFieldSize)),
      outputDir: pickString(2, _kDefaultOutputDir),
      bootstrapReps: max(50, pickInt(3, _kDefaultBootstrapReps)),
      groupFilter: pickString(4, ""),
      maxNodes: max(5, pickInt(5, _kDefaultMaxNodes)),
      pairDumpPath: pickString(6, ""),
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

  /// Aged prior variance (ownVariance), in log² units.
  final double variance;
  final double kalmanGain;

  /// K·√Var(B₋ᵢ), the loading on the shared baseline error.
  final double baselineLoading;
  final double ownVarianceSv;

  _Obs({
    required this.historyIndex,
    required this.position,
    required this.fieldId,
    required this.residual,
    required this.variance,
    required this.kalmanGain,
    required this.baselineLoading,
    required this.ownVarianceSv,
  });
}

// Pair design columns. Regressors and responses are all in log² units.
const _cC = 0;
const _cS = 1;
const _cSNone = 2;
const _cSShared = 3;
const _cSDose1 = 4;
const _cSDose2 = 5;
const _cSDose4 = 6;
const _cSSame = 7;
const _cSDiff = 8;
const _cSUnknown = 9;
const _cSNoneSame = 10;
const _cSNoneDiff = 11;
const _cSSharedSame = 12;
const _cSSharedDiff = 13;
const _cYWinsorized = 14;
const _cYRaw = 15;
const _cYDebiasedW = 16;
const _cYDebiasedRaw = 17;
const _kColumns = 18;
const _kBlock = _kColumns * _kColumns;

const _columnNames = [
  "C",
  "s",
  "s*no_shared",
  "s*shared",
  "s*shared_1",
  "s*shared_2-3",
  "s*shared_4+",
  "s*same_state",
  "s*diff_state",
  "s*state_unknown",
  "s*no_shared*same_state",
  "s*no_shared*diff_state",
  "s*shared*same_state",
  "s*shared*diff_state",
  "y_winsorized",
  "y_raw",
  "y_debiased_winsorized",
  "y_debiased_raw",
];

class _Spec {
  final String name;
  final List<int> terms;

  const _Spec(this.name, this.terms);
}

const _specs = [
  _Spec("C", [_cC]),
  _Spec("C+s", [_cC, _cS]),
  _Spec("s", [_cS]),
  _Spec("shared", [_cSNone, _cSShared]),
  _Spec("shared_dose", [_cSNone, _cSDose1, _cSDose2, _cSDose4]),
  _Spec("region", [_cSSame, _cSDiff, _cSUnknown]),
  _Spec("region_x_shared", [_cSNoneSame, _cSNoneDiff, _cSSharedSame, _cSSharedDiff, _cSUnknown]),
  _Spec("C+region", [_cC, _cSSame, _cSDiff, _cSUnknown]),
];

const _feNames = ["field", "competitor"];
const _yColumns = [_cYWinsorized, _cYRaw, _cYDebiasedW, _cYDebiasedRaw];
const _yNames = ["winsorized", "raw", "debiased_winsorized", "debiased_raw"];

/// One field's centred residuals, before pairs are built.
class _Prep {
  final int fieldId;
  final List<_Obs> unique;
  final List<double> uRaw;
  final List<double> uW;
  final List<double> sqrtVCentred;
  final double meanV;
  final int winsorized;

  _Prep({
    required this.fieldId,
    required this.unique,
    required this.uRaw,
    required this.uW,
    required this.sqrtVCentred,
    required this.meanV,
    required this.winsorized,
  });
}

int _varianceBucket(double meanOwnVarianceSv) {
  for (var (i, edge) in _kVarianceBucketEdges.indexed) {
    if (meanOwnVarianceSv < edge) {
      return i;
    }
  }
  return _kVarianceBucketEdges.length;
}

int _sizeBucket(int n) {
  for (var (i, edge) in _kFieldSizeEdges.indexed) {
    if (n < edge) {
      return i;
    }
  }
  return _kFieldSizeEdges.length;
}

/// Mean-V bucket × field-size bucket, the cells in which β is estimated.
int _cell(double meanOwnVarianceSv, int n) => _varianceBucket(meanOwnVarianceSv) * _kFieldSizeLabels.length + _sizeBucket(n);

/// Per-field sufficient statistics: Z'Z of the transformed pair design, one
/// block per fixed-effect type.
class _Field {
  final int cluster;
  final int n;
  final int pairs;
  final double meanOwnVarianceSv;
  final Float64List moments;

  /// Pairs with a nonzero raw value, per column.
  final Int32List nonzero;
  final int sharedMatches;
  final double sumC;
  final double sumS;
  final int winsorized;

  _Field({
    required this.cluster,
    required this.n,
    required this.pairs,
    required this.meanOwnVarianceSv,
    required this.moments,
    required this.nonzero,
    required this.sharedMatches,
    required this.sumC,
    required this.sumS,
    required this.winsorized,
  });
}

String _f(double v, [int digits = 4]) => v.isFinite ? v.toStringAsFixed(digits) : "";

/// Uppercased state or province, or null when blank or a placeholder.
String? _normalizeState(String? raw) {
  final s = raw?.trim().toUpperCase();
  if (s == null || s.isEmpty || s == "N/A" || s == "NA" || s == "NONE" || s == "-" || s == "--") {
    return null;
  }
  return s;
}

Future<void> _run(
  AnalystDatabase db,
  Console console, {
  required String projectName,
  required int minFieldSize,
  required String outputDir,
  required int bootstrapReps,
  required String groupFilter,
  required int maxNodes,
  required String pairDumpPath,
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

  console.print("Project: $projectName");
  console.print("sportVariance=$sv intraclassCorrelation=${settings.intraclassCorrelation} byStage=${settings.byStage}");
  console.print("Groups: ${groups.map((g) => g.name).join(", ")}");

  // Load events into per-rating histories and per-field lists.
  final histories = <List<_Obs>>[];
  final historyState = <String?>[];
  final fieldIds = <String, int>{};
  final fieldGroup = <int>[];
  final fieldCluster = <int>[];
  final clusterIds = <String, int>{};
  final fieldObs = <List<_Obs>>[];
  int skippedNonRating = 0;
  int skippedNoDiagnostics = 0;
  int totalEvents = 0;
  final loadStart = DateTime.now();

  for (var (groupIndex, group) in groups.indexed) {
    final ratingsRes = project.getRatingsSync(group);
    if (ratingsRes.isErr()) {
      console.print("Skipping ${group.name}; failed to load ratings.");
      continue;
    }
    final ratings = ratingsRes.unwrap();
    console.print("Loading ${group.name}: ${ratings.length} ratings");
    for (final rating in ratings) {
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
            case "kalmanGain":
              kalmanGain = element.doubleValue;
            case "globalBaselineNoise":
              globalBaselineNoise = element.doubleValue;
          }
        }
        if (innovation == null ||
            observedBaseline == null ||
            ownVariance == null ||
            kalmanGain == null ||
            globalBaselineNoise == null) {
          skippedNoDiagnostics++;
          continue;
        }
        totalEvents++;

        final key = "${group.uuid}|${event.matchId}|${event.stageNumber}";
        var fieldId = fieldIds[key];
        if (fieldId == null) {
          fieldId = fieldObs.length;
          fieldIds[key] = fieldId;
          fieldObs.add([]);
          fieldGroup.add(groupIndex);
          fieldCluster.add(clusterIds.putIfAbsent(event.matchId, () => clusterIds.length));
        }

        final obs = _Obs(
          historyIndex: historyIndex,
          position: history.length,
          fieldId: fieldId,
          residual: observedBaseline - innovation,
          variance: ownVariance * sv,
          kalmanGain: kalmanGain,
          baselineLoading: kalmanGain * sqrt(max(0.0, globalBaselineNoise * sv)),
          ownVarianceSv: ownVariance,
        );
        history.add(obs);
        fieldObs[fieldId].add(obs);
      }
      histories.add(history);
      historyState.add(_normalizeState(rating.regionSubdivision));
    }
  }

  console.print("Loaded $totalEvents events into ${fieldObs.length} fields from ${histories.length} ratings "
      "(${DateTime.now().difference(loadStart).inSeconds}s). Skipped $skippedNonRating non-rating, "
      "$skippedNoDiagnostics without diagnostics.");
  final stateCounts = <String, int>{};
  int unknownStates = 0;
  for (final s in historyState) {
    if (s == null) {
      unknownStates++;
    }
    else {
      stateCounts[s] = (stateCounts[s] ?? 0) + 1;
    }
  }
  final topStates = stateCounts.entries.sorted((a, b) => b.value.compareTo(a.value)).take(15);
  console.print("Ratings with a state: ${histories.length - unknownStates}/${histories.length}, "
      "${stateCounts.length} distinct. Top: ${topStates.map((e) => "${e.key}=${e.value}").join(" ")}");

  // Shared-history machinery, as in the RHO command.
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

  final rng = Random(20261103);
  IOSink? dump;
  if (pairDumpPath.isNotEmpty) {
    File(pairDumpPath).parent.createSync(recursive: true);
    dump = File(pairDumpPath).openWrite();
    dump.writeln("field_id,group,cluster,n,mean_v_sv,y_winsorized,y_raw,y_debiased_winsorized,s,c_decayed,shared_matches,state_relation");
  }

  // First pass: centred residuals per field, and the systematic slope β of
  // residual on √V within fields. ρ is a per-field random slope on √V with
  // mean zero (δ_i = √V_i·(√ρ·f + √(1 − ρ)·e_i)), so a nonzero mean slope is
  // a rating bias, and it adds β² to any product-based estimate of ρ.
  final preps = <_Prep>[];
  int duplicateEntries = 0;
  final cellSums = List.generate(_kVarianceBucketLabels.length * _kFieldSizeLabels.length, (_) => Float64List(3));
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
    final n = unique.length;
    if (n < minFieldSize) {
      continue;
    }

    // Raw and winsorized centred residuals.
    final a = unique.map((o) => o.residual).toList();
    final sortedA = a.sorted((x, y) => x.compareTo(y));
    final medianA = _quantile(sortedA, 0.5);
    final madSigma = 1.4826 * _quantile(sortedA.map((r) => (r - medianA).abs()).sorted((x, y) => x.compareTo(y)), 0.5);
    final lo = medianA - _kWinsorSds * madSigma;
    final hi = medianA + _kWinsorSds * madSigma;
    final aw = madSigma > 0 ? a.map((r) => r.clamp(lo, hi)).toList() : a;
    final meanRaw = a.sum / n;
    final meanW = aw.sum / n;
    final sqrtV = unique.map((o) => sqrt(o.variance)).toList();
    final meanSqrtV = sqrtV.sum / n;
    final prep = _Prep(
      fieldId: fieldId,
      unique: unique,
      uRaw: a.map((r) => r - meanRaw).toList(),
      uW: aw.map((r) => r - meanW).toList(),
      sqrtVCentred: sqrtV.map((x) => x - meanSqrtV).toList(),
      meanV: unique.map((o) => o.ownVarianceSv).sum / n,
      winsorized: madSigma > 0 ? a.where((r) => r < lo || r > hi).length : 0,
    );
    preps.add(prep);
    final sums = cellSums[_cell(prep.meanV, n)];
    for (int k = 0; k < n; k++) {
      sums[0] += prep.sqrtVCentred[k] * prep.sqrtVCentred[k];
      sums[1] += prep.sqrtVCentred[k] * prep.uW[k];
      sums[2] += prep.sqrtVCentred[k] * prep.uRaw[k];
    }
  }

  final biasRows = <String>[];
  final cellBetaW = Float64List(cellSums.length);
  final cellBetaRaw = Float64List(cellSums.length);
  for (var (cell, sums) in cellSums.indexed) {
    cellBetaW[cell] = sums[0] > 0 ? sums[1] / sums[0] : 0;
    cellBetaRaw[cell] = sums[0] > 0 ? sums[2] / sums[0] : 0;
  }
  void addBiasRow(String strat, String bucket, bool Function(_Prep) include) {
    final set = preps.where(include).toList();
    double sxx = 0, sxyW = 0, sxyRaw = 0;
    for (final p in set) {
      for (int k = 0; k < p.unique.length; k++) {
        sxx += p.sqrtVCentred[k] * p.sqrtVCentred[k];
        sxyW += p.sqrtVCentred[k] * p.uW[k];
        sxyRaw += p.sqrtVCentred[k] * p.uRaw[k];
      }
    }
    final betaW = sxx > 0 ? sxyW / sxx : double.nan;
    final betaRaw = sxx > 0 ? sxyRaw / sxx : double.nan;
    biasRows.add([strat, bucket, set.length, _f(betaW), _f(betaW * betaW), _f(betaRaw), _f(betaRaw * betaRaw)].join(","));
  }

  addBiasRow("pooled", "all", (_) => true);
  for (var (i, label) in _kVarianceBucketLabels.indexed) {
    addBiasRow("mean_own_variance", label, (p) => _varianceBucket(p.meanV) == i);
  }
  for (var (i, label) in _kFieldSizeLabels.indexed) {
    addBiasRow("field_size", label, (p) => _sizeBucket(p.unique.length) == i);
  }
  for (var (vi, vLabel) in _kVarianceBucketLabels.indexed) {
    for (var (si, sLabel) in _kFieldSizeLabels.indexed) {
      addBiasRow("cell", "$vLabel x $sLabel",
          (p) => _varianceBucket(p.meanV) == vi && _sizeBucket(p.unique.length) == si);
    }
  }
  console.print("Systematic slope of residual on √V (stratification,bucket,fields,beta_w,beta_w²,beta_raw,beta_raw²):");
  for (final row in biasRows) {
    console.print("  $row");
  }

  console.print("Building pair designs...");
  final fields = <_Field>[];
  for (final prep in preps) {
    final fieldId = prep.fieldId;
    final unique = prep.unique;
    final n = unique.length;
    final uRaw = prep.uRaw;
    final uW = prep.uW;
    final cell = _cell(prep.meanV, n);
    final uDebiasedW = [for (int k = 0; k < n; k++) uW[k] - cellBetaW[cell] * prep.sqrtVCentred[k]];
    final uDebiasedRaw = [for (int k = 0; k < n; k++) uRaw[k] - cellBetaRaw[cell] * prep.sqrtVCentred[k]];
    final winsorized = prep.winsorized;

    final nodes = List.generate(n, (i) => i)..shuffle(rng);
    final m = min(n, maxNodes);
    final rows = <Float64List>[];
    final pairNodes = <(int, int)>[];
    int sharedMatches = 0;
    double sumC = 0;
    double sumS = 0;
    final meanV = prep.meanV;

    for (int p = 0; p < m; p++) {
      for (int q = p + 1; q < m; q++) {
        final i = nodes[p];
        final j = nodes[q];
        var oi = unique[i];
        var oj = unique[j];
        if (oi.position > oj.position) {
          (oi, oj) = (oj, oi);
        }
        final histI = histories[oi.historyIndex];
        final histJ = histories[oj.historyIndex];
        final mapJ = positionsFor(oj.historyIndex);
        final decayI = cumulativeLogDecay[oi.historyIndex];
        final decayJ = cumulativeLogDecay[oj.historyIndex];
        double c = 0;
        int shared = 0;
        for (int t = 0; t < oi.position; t++) {
          final pj = mapJ[histI[t].fieldId];
          if (pj == null || pj >= oj.position) {
            continue;
          }
          shared++;
          c += histI[t].baselineLoading *
              histJ[pj].baselineLoading *
              exp((decayI[oi.position] - decayI[t + 1]) + (decayJ[oj.position] - decayJ[pj + 1]));
        }
        final s = sqrt(oi.variance * oj.variance);
        final stateI = historyState[oi.historyIndex];
        final stateJ = historyState[oj.historyIndex];
        final known = stateI != null && stateJ != null;
        final same = known && stateI == stateJ;
        final hasShared = shared > 0;

        final row = Float64List(_kColumns);
        row[_cC] = c;
        row[_cS] = s;
        row[hasShared ? _cSShared : _cSNone] = s;
        if (shared == 1) {
          row[_cSDose1] = s;
        }
        else if (shared >= 2 && shared <= 3) {
          row[_cSDose2] = s;
        }
        else if (shared >= 4) {
          row[_cSDose4] = s;
        }
        if (!known) {
          row[_cSUnknown] = s;
        }
        else if (same) {
          row[_cSSame] = s;
          row[hasShared ? _cSSharedSame : _cSNoneSame] = s;
        }
        else {
          row[_cSDiff] = s;
          row[hasShared ? _cSSharedDiff : _cSNoneDiff] = s;
        }
        row[_cYWinsorized] = uW[i] * uW[j];
        row[_cYRaw] = uRaw[i] * uRaw[j];
        row[_cYDebiasedW] = uDebiasedW[i] * uDebiasedW[j];
        row[_cYDebiasedRaw] = uDebiasedRaw[i] * uDebiasedRaw[j];
        rows.add(row);
        pairNodes.add((p, q));
        sharedMatches += shared;
        sumC += c;
        sumS += s;

        dump?.writeln([
          fieldId,
          groups[fieldGroup[fieldId]].name,
          fieldCluster[fieldId],
          n,
          _f(meanV, 3),
          row[_cYWinsorized].toStringAsExponential(5),
          row[_cYRaw].toStringAsExponential(5),
          row[_cYDebiasedW].toStringAsExponential(5),
          s.toStringAsExponential(5),
          c.toStringAsExponential(5),
          shared,
          !known ? "unknown" : (same ? "same" : "diff"),
        ].join(","));
      }
    }

    final nonzero = Int32List(_kColumns);
    for (final row in rows) {
      for (int k = 0; k < _kColumns; k++) {
        if (row[k] != 0) {
          nonzero[k]++;
        }
      }
    }

    final moments = Float64List(2 * _kBlock);
    void accumulate(int fe, List<Float64List> z) {
      final offset = fe * _kBlock;
      for (final row in z) {
        for (int x = 0; x < _kColumns; x++) {
          final rx = row[x];
          if (rx == 0) {
            continue;
          }
          for (int y = 0; y < _kColumns; y++) {
            moments[offset + x * _kColumns + y] += rx * row[y];
          }
        }
      }
    }

    // Field fixed effect: demean every column over the field's pairs.
    final colMeans = Float64List(_kColumns);
    for (final row in rows) {
      for (int k = 0; k < _kColumns; k++) {
        colMeans[k] += row[k] / rows.length;
      }
    }
    accumulate(0, [
      for (final row in rows) Float64List.fromList([for (int k = 0; k < _kColumns; k++) row[k] - colMeans[k]]),
    ]);

    // Competitor-in-field fixed effect on a complete graph of m nodes:
    // α_p = (r_p − T/(m − 1))/(m − 2), with r_p the sum over p's pairs and
    // T the sum over all pairs.
    final nodeSums = List.generate(m, (_) => Float64List(_kColumns));
    final totals = Float64List(_kColumns);
    for (var (k, row) in rows.indexed) {
      final (p, q) = pairNodes[k];
      for (int col = 0; col < _kColumns; col++) {
        nodeSums[p][col] += row[col];
        nodeSums[q][col] += row[col];
        totals[col] += row[col];
      }
    }
    final alpha = [
      for (int p = 0; p < m; p++)
        Float64List.fromList([for (int col = 0; col < _kColumns; col++) (nodeSums[p][col] - totals[col] / (m - 1)) / (m - 2)]),
    ];
    accumulate(1, [
      for (var (k, row) in rows.indexed)
        Float64List.fromList([
          for (int col = 0; col < _kColumns; col++) row[col] - alpha[pairNodes[k].$1][col] - alpha[pairNodes[k].$2][col],
        ]),
    ]);

    fields.add(_Field(
      cluster: fieldCluster[fieldId],
      n: n,
      pairs: rows.length,
      meanOwnVarianceSv: meanV,
      moments: moments,
      nonzero: nonzero,
      sharedMatches: sharedMatches,
      sumC: sumC,
      sumS: sumS,
      winsorized: winsorized,
    ));
  }
  await dump?.close();

  final totalPairs = fields.map((f) => f.pairs).sum;
  console.print("${fields.length} fields with N >= $minFieldSize, $totalPairs pairs "
      "($duplicateEntries duplicate entries dropped). Winsorized "
      "${_f(100 * fields.map((f) => f.winsorized).sum / max(1, fields.map((f) => f.n).sum), 2)}% of residuals.");
  if (fields.isEmpty) {
    return;
  }

  final strata = <(String, String, List<_Field>, int)>[
    ("pooled", "all", fields, bootstrapReps),
    for (var (i, label) in _kVarianceBucketLabels.indexed)
      ("mean_own_variance", label, fields.where((f) => _varianceBucket(f.meanOwnVarianceSv) == i).toList(),
          _kStratumBootstrapReps),
    for (var (i, label) in _kFieldSizeLabels.indexed)
      ("field_size", label, fields.where((f) => _sizeBucket(f.n) == i).toList(), _kStratumBootstrapReps),
  ];

  final fitRows = <String>[];
  final summaryRows = <String>[];
  final report = StringBuffer();
  for (final (strat, bucket, set, reps) in strata) {
    if (set.isEmpty) {
      continue;
    }
    console.print("Fitting $strat / $bucket (${set.length} fields)...");
    final pairs = set.map((f) => f.pairs).sum;
    int nz(int col) => set.map((f) => f.nonzero[col]).sum;
    final shared = nz(_cSShared);
    final known = nz(_cSSame) + nz(_cSDiff);
    summaryRows.add([
      strat,
      bucket,
      set.length,
      pairs,
      _f(set.map((f) => f.n).sum / set.length, 1),
      _f(set.map((f) => f.meanOwnVarianceSv).sum / set.length, 2),
      _f(shared / pairs),
      _f(shared == 0 ? double.nan : set.map((f) => f.sharedMatches).sum / shared, 2),
      _f(nz(_cSDose1) / pairs),
      _f(nz(_cSDose2) / pairs),
      _f(nz(_cSDose4) / pairs),
      _f(known / pairs),
      _f(known == 0 ? double.nan : nz(_cSSame) / known),
      _f(nz(_cSNoneSame) + nz(_cSNoneDiff) == 0
          ? double.nan
          : nz(_cSNoneSame) / (nz(_cSNoneSame) + nz(_cSNoneDiff))),
      _f(nz(_cSSharedSame) + nz(_cSSharedDiff) == 0
          ? double.nan
          : nz(_cSSharedSame) / (nz(_cSSharedSame) + nz(_cSSharedDiff))),
      _f(set.map((f) => f.sumC).sum / set.map((f) => f.sumS).sum),
    ].join(","));

    final point = _sumMoments(set);
    final boot = _bootstrap(set, reps, rng);
    report.writeln("");
    report.writeln("== $strat / $bucket: ${set.length} fields, $pairs pairs, shared ${_f(100 * shared / pairs, 1)}%, "
        "same state ${_f(known == 0 ? double.nan : 100 * nz(_cSSame) / known, 1)}% of known");
    for (int fe = 0; fe < 2; fe++) {
      for (var (yi, yCol) in _yColumns.indexed) {
        for (var (si, spec) in _specs.indexed) {
          final coef = _solve(point, fe * _kBlock, spec.terms, yCol);
          final parts = <String>[];
          for (var (ti, term) in spec.terms.indexed) {
            final draws = boot[fe][yi][si][ti]..sort();
            final estimate = coef == null ? double.nan : coef[ti];
            final ciLow = _quantile(draws, 0.025);
            final ciHigh = _quantile(draws, 0.975);
            fitRows.add([
              _feNames[fe],
              _yNames[yi],
              strat,
              bucket,
              spec.name,
              _columnNames[term],
              _f(estimate),
              _f(ciLow),
              _f(ciHigh),
              set.length,
              pairs,
              nz(term),
            ].join(","));
            parts.add("${_columnNames[term]} ${_f(estimate, 3)} [${_f(ciLow, 3)}, ${_f(ciHigh, 3)}]");
          }
          report.writeln("  ${_feNames[fe]}/${_yNames[yi]} ${spec.name}: ${parts.join("; ")}");
        }
      }
    }
  }

  Directory(outputDir).createSync(recursive: true);
  File("$outputDir/fits.csv").writeAsStringSync(
      "fixed_effect,response,stratification,bucket,spec,term,coef,ci_low,ci_high,fields,pairs,pairs_nonzero\n"
      "${fitRows.join("\n")}\n");
  File("$outputDir/pair_summary.csv").writeAsStringSync(
      "stratification,bucket,fields,pairs,mean_n,mean_v_sv,frac_shared,mean_shared_matches_if_shared,"
      "frac_shared_1,frac_shared_2_3,frac_shared_4plus,frac_state_known,frac_same_state_if_known,"
      "frac_same_state_no_shared,frac_same_state_shared,implied_ratio_sumC_over_sumS\n"
      "${summaryRows.join("\n")}\n");
  File("$outputDir/bias.csv").writeAsStringSync(
      "stratification,bucket,fields,beta_winsorized,beta_winsorized_sq,beta_raw,beta_raw_sq\n"
      "${biasRows.join("\n")}\n");

  final buf = StringBuffer();
  buf.writeln("");
  buf.writeln("LLR ρ pair test — $projectName, ${fields.length} fields (N >= $minFieldSize), $totalPairs pairs, "
      "up to $maxNodes competitors per field");
  buf.writeln("Configured ρ = ${settings.intraclassCorrelation}. Coefficients on s = √(V_i V_j) are implied ρ; "
      "the coefficient on C is the ratio of realised to filter-implied covariance.");
  buf.writeln("Pair summary:");
  buf.writeln("  stratification,bucket,fields,pairs,mean_n,mean_v_sv,frac_shared,mean_shared_if_shared,"
      "frac_1,frac_2_3,frac_4plus,frac_state_known,frac_same_if_known,frac_same_no_shared,frac_same_shared,sumC/sumS");
  for (final row in summaryRows) {
    buf.writeln("  $row");
  }
  buf.write(report);
  buf.writeln("");
  buf.writeln("Wrote fits.csv, pair_summary.csv, and bias.csv to $outputDir");
  if (pairDumpPath.isNotEmpty) {
    buf.writeln("Wrote pair rows to $pairDumpPath");
  }
  console.print(buf.toString());
}

Float64List _sumMoments(Iterable<_Field> fields) {
  final out = Float64List(2 * _kBlock);
  for (final f in fields) {
    for (int k = 0; k < out.length; k++) {
      out[k] += f.moments[k];
    }
  }
  return out;
}

/// Bootstrap coefficient draws indexed [fixed effect][response][spec][term],
/// resampling matches with replacement.
List<List<List<List<List<double>>>>> _bootstrap(List<_Field> fields, int reps, Random rng) {
  final byCluster = <int, Float64List>{};
  for (final f in fields) {
    final sums = byCluster.putIfAbsent(f.cluster, () => Float64List(2 * _kBlock));
    for (int k = 0; k < sums.length; k++) {
      sums[k] += f.moments[k];
    }
  }
  final clusters = byCluster.values.toList();
  final draws = List.generate(
    2,
    (_) => List.generate(
      _yColumns.length,
      (_) => [for (final spec in _specs) List.generate(spec.terms.length, (_) => <double>[])],
    ),
  );
  if (clusters.length < 10) {
    return draws;
  }
  final total = Float64List(2 * _kBlock);
  for (int r = 0; r < reps; r++) {
    total.fillRange(0, total.length, 0);
    for (int k = 0; k < clusters.length; k++) {
      final c = clusters[rng.nextInt(clusters.length)];
      for (int x = 0; x < total.length; x++) {
        total[x] += c[x];
      }
    }
    for (int fe = 0; fe < 2; fe++) {
      for (var (yi, yCol) in _yColumns.indexed) {
        for (var (si, spec) in _specs.indexed) {
          final coef = _solve(total, fe * _kBlock, spec.terms, yCol);
          if (coef == null) {
            continue;
          }
          for (int ti = 0; ti < coef.length; ti++) {
            draws[fe][yi][si][ti].add(coef[ti]);
          }
        }
      }
    }
  }
  return draws;
}

/// OLS coefficients of column [y] on [terms] from a Z'Z block, or null when
/// the design is singular in this subset.
List<double>? _solve(Float64List moments, int offset, List<int> terms, int y) {
  final k = terms.length;
  final a = [
    for (int r = 0; r < k; r++)
      [
        for (int c = 0; c < k; c++) moments[offset + terms[r] * _kColumns + terms[c]],
        moments[offset + terms[r] * _kColumns + y],
      ],
  ];
  double maxDiagonal = 0;
  for (int r = 0; r < k; r++) {
    maxDiagonal = max(maxDiagonal, a[r][r].abs());
  }
  if (maxDiagonal == 0) {
    return null;
  }
  for (int col = 0; col < k; col++) {
    var pivot = col;
    for (int r = col + 1; r < k; r++) {
      if (a[r][col].abs() > a[pivot][col].abs()) {
        pivot = r;
      }
    }
    if (a[pivot][col].abs() <= 1e-12 * maxDiagonal) {
      return null;
    }
    final tmp = a[col];
    a[col] = a[pivot];
    a[pivot] = tmp;
    for (int r = col + 1; r < k; r++) {
      final factor = a[r][col] / a[col][col];
      for (int c = col; c <= k; c++) {
        a[r][c] -= factor * a[col][c];
      }
    }
  }
  final out = List.filled(k, 0.0);
  for (int r = k - 1; r >= 0; r--) {
    double v = a[r][k];
    for (int c = r + 1; c < k; c++) {
      v -= a[r][c] * out[c];
    }
    out[r] = v / a[r][r];
  }
  return out;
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
