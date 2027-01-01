/*
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */

/// Division link bridge: how comparable are Latent Log-Ratio ratings across
/// divisions, and how stable is that comparison over time?
///
/// Two analyses on a rating project (default L2s Main LLR, i.e. major matches
/// only, so there are essentially no classifier stages in the data):
///
/// 1. Cross-division bridge. People who hold ratings in two rating groups are
///    paired up (identity: ShooterRating.equalsShooter with
///    allPossibleMemberNumbers: true). For each pair of groups we compare their
///    snapshot ratings at the end of a window using an errors-in-variables fit:
///    each rating's posterior variance V is treated as measurement error, the
///    true-score variances are var(obs) - mean(V), and the loading
///    lambda = sd_true(y) / sd_true(x) says how many units of y a unit of x is
///    worth. OLS slopes in both directions are printed as brackets, since OLS
///    attenuates when both axes are noisy.
///
/// 2. Stability. The same quantities are computed in two disjoint windows
///    (A ends where B begins). 2a compares each group's ratings for shooters
///    present in both windows (datum drift: mean shift; scale drift: lambda).
///    2b compares the cross-division loading and offset between windows.
///
/// Units are internal LLR log units unless noted. A shift of d means a factor
/// of exp(d) in expected performance ratio.
///
/// Caveats the output cannot remove: people who appear in two divisions are
/// not a random sample (they skew toward majors and the top end), and V does
/// not include person-by-division skill differences, so the corrected lambda
/// is still a bit attenuated.
///
/// Run: dart run bin/db_oneoffs.dart DLB

import "dart:io";
import "dart:math";

import "package:collection/collection.dart";
import "package:dart_console/dart_console.dart";
import "package:shooting_sports_analyst/console/labeled_progress_bar.dart";
import "package:shooting_sports_analyst/console/repl.dart";
import "package:shooting_sports_analyst/data/database/analyst_database.dart";
import "package:shooting_sports_analyst/data/database/match/rating_project_database.dart";
import "package:shooting_sports_analyst/data/database/schema/ratings.dart";
import "package:shooting_sports_analyst/data/ranking/raters/latentlog/latent_log_rating_event.dart";
import "package:shooting_sports_analyst/data/ranking/model/shooter_rating.dart";
import "package:shooting_sports_analyst/data/ranking/raters/latentlog/latent_log_settings.dart";

import "base.dart";

const String kDefaultLlrProjectName = "L2s Main LLR";
const String kDefaultSplitDate = "2024-01-01";
const int kDefaultWindowYears = 2;
const int kDefaultRecencyDays = 365;
const int kDefaultMinMatches = 4;
const int kDefaultMinPairN = 30;
const int kDefaultBootstrapReps = 500;

/// LatentLogRatingEvent keeps six doubles (oldVariance, oldDispersion,
/// oldMomentum, and their changes). Events with fewer are not LLR events.
const int kLlrEventDoubleCount = 6;

/// Member numbers that are not identities.
const Set<String> kIgnoredNumbers = {"", "INVALID", "FOREIGN", "FR", "NONE"};

class DivisionLinkBridgeCommand extends DbOneoffCommand {
  DivisionLinkBridgeCommand(AnalystDatabase db) : super(db);

  @override
  final String key = "DLB";

  @override
  final String title = "Division Link Bridge";

  @override
  String? get description =>
      "Pairs shooters rated in two groups of L2s Main LLR, fits an errors-in-variables "
      "offset and scale between each pair of groups, and checks how stable those and "
      "each group's own datum are across two disjoint time windows.";

  @override
  List<MenuArgument> get arguments => [
        StringMenuArgument(
          label: "Project",
          required: false,
          defaultValue: kDefaultLlrProjectName,
          description: "Rating project name.",
        ),
        StringMenuArgument(
          label: "Split date",
          required: false,
          defaultValue: kDefaultSplitDate,
          description: "YYYY-MM-DD where window A ends and window B begins.",
        ),
        IntMenuArgument(
          label: "Window years",
          required: false,
          defaultValue: kDefaultWindowYears,
          description: "Length of each window in years.",
        ),
        IntMenuArgument(
          label: "Recency days",
          required: false,
          defaultValue: kDefaultRecencyDays,
          description: "A snapshot needs a rated event within this many days before the window end.",
        ),
        IntMenuArgument(
          label: "Min matches in window",
          required: false,
          defaultValue: kDefaultMinMatches,
          description: "Distinct rated matches needed inside a window for a snapshot to count.",
        ),
        StringMenuArgument(
          label: "Groups",
          required: false,
          defaultValue: "",
          description: "Comma-separated, case-insensitive substrings of group labels to include; blank means all. "
              "A term prefixed with '-' excludes the group whose label matches it exactly (e.g. -LO/CO).",
        ),
        IntMenuArgument(
          label: "Min pair n",
          required: false,
          defaultValue: kDefaultMinPairN,
          description: "Minimum paired shooters before a group pair is reported.",
        ),
        IntMenuArgument(
          label: "Bootstrap reps",
          required: false,
          defaultValue: kDefaultBootstrapReps,
          description: "Person-level bootstrap repetitions for confidence intervals.",
        ),
        StringMenuArgument(
          label: "Points CSV",
          required: false,
          defaultValue: "",
          description: "Optional path; writes every cross-division pair point for offline analysis.",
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
      splitDateString: _arg<String>(arguments, "Split date", kDefaultSplitDate).trim(),
      windowYears: _arg<int>(arguments, "Window years", kDefaultWindowYears),
      recencyDays: _arg<int>(arguments, "Recency days", kDefaultRecencyDays),
      minMatches: _arg<int>(arguments, "Min matches in window", kDefaultMinMatches),
      groupFilter: _arg<String>(arguments, "Groups", "").trim(),
      minPairN: _arg<int>(arguments, "Min pair n", kDefaultMinPairN),
      bootstrapReps: _arg<int>(arguments, "Bootstrap reps", kDefaultBootstrapReps),
      pointsCsvPath: _arg<String>(arguments, "Points CSV", "").trim(),
    );
  }
}

// ---------------------------------------------------------------------------
// Data structures
// ---------------------------------------------------------------------------

/// A rating group and the ratings loaded for it.
final class _GroupData {
  _GroupData(this.group, this.label, this.ratings);

  final RatingGroup group;
  final String label;
  final List<DbShooterRating> ratings;
}

/// A reference to one rating within one group.
final class _Ref {
  _Ref(this.groupIndex, this.rating);

  final int groupIndex;
  final DbShooterRating rating;
}

/// The state of a rating at the end of a window.
final class _Snap {
  _Snap({required this.rating, required this.variance, required this.matches});

  final double rating;
  final double variance;
  final int matches;
}

/// One paired observation: x and y with their measurement variances.
final class _Pt {
  _Pt({
    required this.x,
    required this.y,
    required this.vx,
    required this.vy,
    required this.person,
  });

  final double x;
  final double y;
  final double vx;
  final double vy;
  final String person;
}

/// Errors-in-variables fit of y on x.
final class _Fit {
  _Fit({
    required this.n,
    required this.meanX,
    required this.meanY,
    required this.olsYOnX,
    required this.olsXOnY,
    required this.lambda,
    required this.disattenuatedR,
    required this.intercept,
    required this.offsetAtRef,
  });

  final int n;
  final double meanX;
  final double meanY;

  /// Mean of y - x.
  double get shift => meanY - meanX;

  /// Slope of y regressed on x (attenuated toward 0 by noise in x).
  final double olsYOnX;

  /// Slope of y implied by regressing x on y (inflated by noise in y).
  final double olsXOnY;

  /// Sign(cov) * sd_true(y) / sd_true(x), or null if a true variance is not positive.
  final double? lambda;

  /// cov / sqrt(true var x * true var y); can exceed 1 from sampling noise.
  final double? disattenuatedR;

  /// Intercept of y at x = 0 under lambda.
  final double? intercept;

  /// Predicted y - x at the reference x under lambda.
  final double? offsetAtRef;
}

/// A fit with bootstrap intervals.
final class _FitCi {
  _FitCi({
    required this.fit,
    required this.lambdaLo,
    required this.lambdaHi,
    required this.lambdaSe,
    required this.offsetLo,
    required this.offsetHi,
    required this.offsetSe,
    required this.shiftLo,
    required this.shiftHi,
  });

  final _Fit fit;
  final double? lambdaLo;
  final double? lambdaHi;
  final double? lambdaSe;
  final double? offsetLo;
  final double? offsetHi;
  final double? offsetSe;
  final double? shiftLo;
  final double? shiftHi;
}

/// Disjoint-set over integer ids.
final class _UnionFind {
  final Map<int, int> _parent = {};

  int find(int a) {
    _parent.putIfAbsent(a, () => a);
    var root = a;
    while (_parent[root] != root) {
      root = _parent[root]!;
    }
    var cur = a;
    while (_parent[cur] != root) {
      final next = _parent[cur]!;
      _parent[cur] = root;
      cur = next;
    }
    return root;
  }

  void union(int a, int b) {
    final ra = find(a);
    final rb = find(b);
    if (ra != rb) {
      _parent[ra] = rb;
    }
  }
}

// ---------------------------------------------------------------------------
// Main orchestration
// ---------------------------------------------------------------------------

Future<void> _run(
  AnalystDatabase db,
  Console console, {
  required String projectName,
  required String splitDateString,
  required int windowYears,
  required int recencyDays,
  required int minMatches,
  required String groupFilter,
  required int minPairN,
  required int bootstrapReps,
  required String pointsCsvPath,
}) async {
  final project = await db.getRatingProjectByName(projectName);
  if (project == null) {
    console.print("Rating project not found: $projectName");
    return;
  }
  final split = DateTime.tryParse(splitDateString);
  if (split == null) {
    console.print("Invalid split date: $splitDateString (expected YYYY-MM-DD)");
    return;
  }

  final startA = DateTime(split.year - windowYears, split.month, split.day);
  final endA = split;
  final startB = split;
  final endB = DateTime(split.year + windowYears, split.month, split.day);

  if (!project.dbGroups.isLoaded) {
    await project.dbGroups.load();
  }

  final allTerms = groupFilter.split(",").map((s) => s.trim().toLowerCase()).where((s) => s.isNotEmpty).toList();
  final filterTerms = allTerms.where((t) => !t.startsWith("-")).toList();
  final excludeTerms = allTerms.where((t) => t.startsWith("-")).map((t) => t.substring(1)).toSet();

  // Load the ratings of each group.
  final groups = <_GroupData>[];
  for (final group in project.groups) {
    final label = group.uiLabel;
    if (excludeTerms.contains(label.toLowerCase())) {
      continue;
    }
    if (filterTerms.isNotEmpty && !filterTerms.any((t) => label.toLowerCase().contains(t))) {
      continue;
    }
    final res = await project.getRatings(group);
    if (res.isErr()) {
      console.print("Error loading ratings for $label: ${res.unwrapErr()}");
      continue;
    }
    final ratings = res.unwrap();
    if (ratings.isEmpty) {
      continue;
    }
    groups.add(_GroupData(group, label, ratings));
  }
  if (groups.length < 2) {
    console.print("Need at least two rating groups with ratings; found ${groups.length}.");
    return;
  }

  final llrSettings = LatentLogSettings();

  // Snapshots at the end of each window, for every rating that could qualify.
  final snapA = <int, _Snap>{};
  final snapB = <int, _Snap>{};
  var wrongKind = 0;
  final totalRatings = groups.fold<int>(0, (sum, g) => sum + g.ratings.length);
  final snapBar = LabeledProgressBar(
    maxValue: totalRatings,
    canHaveErrors: false,
    initialLabel: "Snapshotting ratings…",
  );
  for (final g in groups) {
    for (final r in g.ratings) {
      snapBar.tick(g.label);
      if (!r.lastSeen.isBefore(startA) && r.firstSeen.isBefore(endA)) {
        final s = _snapshot(db, r, startA, endA, minMatches, recencyDays, llrSettings);
        if (s == _wrongKindSentinel) {
          wrongKind++;
        }
        else if (s != null) {
          snapA[r.id] = s;
        }
      }
      if (!r.lastSeen.isBefore(startB) && r.firstSeen.isBefore(endB)) {
        final s = _snapshot(db, r, startB, endB, minMatches, recencyDays, llrSettings);
        if (s == _wrongKindSentinel) {
          wrongKind++;
        }
        else if (s != null) {
          snapB[r.id] = s;
        }
      }
    }
  }
  snapBar.complete();

  // Link ratings across groups into people.
  final people = _linkPeople(project, groups);

  final rng = Random(42);
  final pairsA = _collectPairs(groups, people.valid, snapA);
  final pairsB = _collectPairs(groups, people.valid, snapB);

  // Output.
  final buf = StringBuffer();
  buf.writeln("══════════════════════════════════════════════════════════════");
  buf.writeln("Division Link Bridge — $projectName");
  buf.writeln("Window A: ${_ymd(startA)} to ${_ymd(endA)} | Window B: ${_ymd(startB)} to ${_ymd(endB)}");
  buf.writeln(
    "Snapshot rule: >= $minMatches distinct rated matches in the window, last rated event "
    "within $recencyDays days of window end.",
  );
  buf.writeln("Identity: ShooterRating.equalsShooter(allPossibleMemberNumbers: true), then one rating per group.");
  buf.writeln("Units: internal LLR log units. exp(x) is a performance ratio. Bootstrap: $bootstrapReps person-level reps.");
  buf.writeln("══════════════════════════════════════════════════════════════");
  buf.writeln("");
  buf.writeln("Groups:");
  for (final (i, g) in groups.indexed) {
    buf.writeln(
      "  [$i] ${g.label}: ${g.ratings.length} ratings | snapshots A ${g.ratings.where((r) => snapA.containsKey(r.id)).length}"
      " | B ${g.ratings.where((r) => snapB.containsKey(r.id)).length}",
    );
  }
  buf.writeln(
    "People linked across groups: ${people.valid.length} | components with two ratings in one group "
    "(skipped): ${people.ambiguous} | events not in LLR format (skipped): $wrongKind",
  );
  buf.writeln("");

  _writePopulation(buf, groups, snapA, snapB);

  _writeLinkTables(
    buf,
    groups: groups,
    pairsA: pairsA,
    pairsB: pairsB,
    minPairN: minPairN,
    reps: bootstrapReps,
    rng: rng,
  );

  _writeTemporalStability(
    buf,
    groups: groups,
    snapA: snapA,
    snapB: snapB,
    minPairN: minPairN,
    reps: bootstrapReps,
    rng: rng,
  );

  if (pointsCsvPath.isNotEmpty) {
    _writePointsCsv(pointsCsvPath, groups, pairsA, pairsB);
    buf.writeln("Wrote pair points to $pointsCsvPath");
  }

  console.print(buf.toString());
}

// ---------------------------------------------------------------------------
// Snapshots
// ---------------------------------------------------------------------------

final _Snap _wrongKindSentinel = _Snap(rating: double.nan, variance: double.nan, matches: -1);

/// The state of [r] at the end of [[start], [end]), or null if it does not qualify.
_Snap? _snapshot(
  AnalystDatabase db,
  DbShooterRating r,
  DateTime start,
  DateTime end,
  int minMatches,
  int recencyDays,
  LatentLogSettings settings,
) {
  final events = db.getRatingEventsForSync(r, after: start, before: end);
  if (events.isEmpty) {
    return null;
  }
  events.sort((a, b) => b.dateAndStageNumber.compareTo(a.dateAndStageNumber));

  final ratedMatches = <String>{};
  DateTime? lastRated;
  for (final e in events) {
    if (e.nonRatingResultReason != null) {
      continue;
    }
    ratedMatches.add(e.matchId);
    if (lastRated == null || e.date.isAfter(lastRated)) {
      lastRated = e.date;
    }
  }
  if (ratedMatches.length < minMatches || lastRated == null) {
    return null;
  }
  if (end.difference(lastRated).inDays > recencyDays) {
    return null;
  }

  final latest = events.first;
  if (latest.doubleData.length < kLlrEventDoubleCount) {
    return _wrongKindSentinel;
  }
  final wrapped = LatentLogRatingEvent.wrap(latest, settings: settings);
  return _Snap(
    rating: wrapped.newRating,
    variance: wrapped.newVariance,
    matches: ratedMatches.length,
  );
}

// ---------------------------------------------------------------------------
// Identity linking
// ---------------------------------------------------------------------------

String _normalizeNumber(String s) => s.toUpperCase().replaceAll(RegExp(r"[^A-Z0-9]"), "");

({List<List<_Ref>> valid, int ambiguous}) _linkPeople(DbRatingProject project, List<_GroupData> groups) {
  // Candidate pairs share a normalized member number. Confirm each with
  // equalsShooter on the wrapped ratings.
  final index = <String, List<_Ref>>{};
  final refById = <int, _Ref>{};
  for (final (gi, g) in groups.indexed) {
    for (final r in g.ratings) {
      refById[r.id] = _Ref(gi, r);
      for (final n in r.allPossibleMemberNumbers) {
        final key = _normalizeNumber(n);
        if (kIgnoredNumbers.contains(key)) {
          continue;
        }
        index.putIfAbsent(key, () => []).add(_Ref(gi, r));
      }
    }
  }

  final wrappedCache = <int, ShooterRating>{};
  ShooterRating wrap(DbShooterRating r) => wrappedCache.putIfAbsent(r.id, () => project.wrapDbRatingSync(r));

  final uf = _UnionFind();
  final tested = <String>{};
  for (final refs in index.values) {
    if (refs.length < 2) {
      continue;
    }
    for (var i = 0; i < refs.length; i++) {
      for (var j = i + 1; j < refs.length; j++) {
        final a = refs[i];
        final b = refs[j];
        if (a.groupIndex == b.groupIndex) {
          continue;
        }
        final lo = min(a.rating.id, b.rating.id);
        final hi = max(a.rating.id, b.rating.id);
        if (!tested.add("$lo:$hi")) {
          continue;
        }
        if (wrap(a.rating).equalsShooter(wrap(b.rating), allPossibleMemberNumbers: true)) {
          uf.union(a.rating.id, b.rating.id);
        }
      }
    }
  }

  final components = <int, List<_Ref>>{};
  final linkedIds = <int>{};
  for (final key in tested) {
    final parts = key.split(":");
    linkedIds.add(int.parse(parts[0]));
    linkedIds.add(int.parse(parts[1]));
  }
  for (final id in linkedIds) {
    if (!refById.containsKey(id)) {
      continue;
    }
    components.putIfAbsent(uf.find(id), () => []).add(refById[id]!);
  }

  final valid = <List<_Ref>>[];
  var ambiguous = 0;
  for (final refs in components.values) {
    if (refs.length < 2) {
      continue;
    }
    final groupCount = refs.map((r) => r.groupIndex).toSet().length;
    if (groupCount != refs.length) {
      ambiguous++;
      continue;
    }
    valid.add(refs);
  }
  return (valid: valid, ambiguous: ambiguous);
}

/// Pairs keyed "gi|gj" (gi < gj): x from group gi, y from group gj.
Map<String, List<_Pt>> _collectPairs(
  List<_GroupData> groups,
  List<List<_Ref>> people,
  Map<int, _Snap> snaps,
) {
  final out = <String, List<_Pt>>{};
  for (final refs in people) {
    for (var i = 0; i < refs.length; i++) {
      for (var j = 0; j < refs.length; j++) {
        final a = refs[i];
        final b = refs[j];
        if (a.groupIndex >= b.groupIndex) {
          continue;
        }
        final sa = snaps[a.rating.id];
        final sb = snaps[b.rating.id];
        if (sa == null || sb == null) {
          continue;
        }
        out.putIfAbsent("${a.groupIndex}|${b.groupIndex}", () => []).add(_Pt(
              x: sa.rating,
              y: sb.rating,
              vx: sa.variance,
              vy: sb.variance,
              person: "${a.rating.firstName} ${a.rating.lastName} ${a.rating.memberNumber}",
            ));
      }
    }
  }
  return out;
}

// ---------------------------------------------------------------------------
// Statistics
// ---------------------------------------------------------------------------

double _mean(Iterable<double> v) => v.isEmpty ? double.nan : v.sum / v.length;

double _sampleVariance(List<double> v) {
  if (v.length < 2) {
    return double.nan;
  }
  final m = _mean(v);
  return v.map((x) => (x - m) * (x - m)).sum / (v.length - 1);
}

double _percentile(List<double> sortedValues, double p) {
  if (sortedValues.isEmpty) {
    return double.nan;
  }
  final idx = ((sortedValues.length - 1) * p).round();
  return sortedValues[idx];
}

_Fit? _fit(List<_Pt> pts, double? xRef) {
  final n = pts.length;
  if (n < 3) {
    return null;
  }
  final mx = _mean(pts.map((p) => p.x));
  final my = _mean(pts.map((p) => p.y));
  var sxx = 0.0;
  var syy = 0.0;
  var sxy = 0.0;
  for (final p in pts) {
    final dx = p.x - mx;
    final dy = p.y - my;
    sxx += dx * dx;
    syy += dy * dy;
    sxy += dx * dy;
  }
  sxx /= (n - 1);
  syy /= (n - 1);
  sxy /= (n - 1);
  if (sxx <= 0 || syy <= 0 || sxy == 0) {
    return null;
  }
  final mvx = _mean(pts.map((p) => p.vx));
  final mvy = _mean(pts.map((p) => p.vy));
  final trueX = sxx - mvx;
  final trueY = syy - mvy;

  double? lambda;
  double? rDis;
  double? intercept;
  double? offsetAtRef;
  if (trueX > 0 && trueY > 0) {
    lambda = sxy.sign * sqrt(trueY / trueX);
    rDis = sxy / sqrt(trueX * trueY);
    intercept = my - lambda * mx;
    if (xRef != null) {
      offsetAtRef = my + lambda * (xRef - mx) - xRef;
    }
  }
  return _Fit(
    n: n,
    meanX: mx,
    meanY: my,
    olsYOnX: sxy / sxx,
    olsXOnY: syy / sxy,
    lambda: lambda,
    disattenuatedR: rDis,
    intercept: intercept,
    offsetAtRef: offsetAtRef,
  );
}

_FitCi? _fitWithCi(List<_Pt> pts, double? xRef, int reps, Random rng) {
  final fit = _fit(pts, xRef);
  if (fit == null) {
    return null;
  }
  final lambdas = <double>[];
  final offsets = <double>[];
  final shifts = <double>[];
  for (var rep = 0; rep < reps; rep++) {
    final sample = [for (var i = 0; i < pts.length; i++) pts[rng.nextInt(pts.length)]];
    final f = _fit(sample, xRef);
    if (f == null) {
      continue;
    }
    shifts.add(f.shift);
    if (f.lambda != null) {
      lambdas.add(f.lambda!);
    }
    if (f.offsetAtRef != null) {
      offsets.add(f.offsetAtRef!);
    }
  }
  lambdas.sort();
  offsets.sort();
  shifts.sort();
  double? se(List<double> v) => v.length < 10 ? null : sqrt(_sampleVariance(v));
  double? pct(List<double> v, double p) => v.length < 10 ? null : _percentile(v, p);
  return _FitCi(
    fit: fit,
    lambdaLo: pct(lambdas, 0.025),
    lambdaHi: pct(lambdas, 0.975),
    lambdaSe: se(lambdas),
    offsetLo: pct(offsets, 0.025),
    offsetHi: pct(offsets, 0.975),
    offsetSe: se(offsets),
    shiftLo: pct(shifts, 0.025),
    shiftHi: pct(shifts, 0.975),
  );
}

// ---------------------------------------------------------------------------
// Reporting
// ---------------------------------------------------------------------------

String _ymd(DateTime d) => d.toIso8601String().split("T").first;

String _f(double? v, {int digits = 3, int width = 0, bool sign = false}) {
  if (v == null || v.isNaN || v.isInfinite) {
    return "n/a".padLeft(width);
  }
  final s = v.toStringAsFixed(digits);
  final withSign = sign && v >= 0 ? "+$s" : s;
  return withSign.padLeft(width);
}

String _range(double? lo, double? hi, {int digits = 3, bool sign = false}) {
  if (lo == null || hi == null) {
    return "[n/a]";
  }
  return "[${_f(lo, digits: digits, sign: sign)},${_f(hi, digits: digits, sign: sign)}]";
}

void _writePopulation(
  StringBuffer buf,
  List<_GroupData> groups,
  Map<int, _Snap> snapA,
  Map<int, _Snap> snapB,
) {
  buf.writeln("POPULATION AT SNAPSHOT (qualifying shooters per group)");
  buf.writeln("  sd_true removes the mean posterior variance: sqrt(var(obs) - mean(V)).");
  for (final (label, snaps) in [("A", snapA), ("B", snapB)]) {
    buf.writeln("  Window $label");
    for (final g in groups) {
      final rs = [for (final r in g.ratings) if (snaps.containsKey(r.id)) snaps[r.id]!];
      if (rs.length < 5) {
        continue;
      }
      final ratings = rs.map((s) => s.rating).toList()..sort();
      final varObs = _sampleVariance(ratings);
      final meanV = _mean(rs.map((s) => s.variance));
      final sdTrue = varObs - meanV > 0 ? sqrt(varObs - meanV) : null;
      buf.writeln(
        "    ${g.label.padRight(24)} n=${rs.length.toString().padLeft(5)}"
        "  mean=${_f(_mean(ratings), width: 7)}  sd=${_f(sqrt(varObs), width: 6)}  sd_true=${_f(sdTrue, width: 6)}"
        "  p10=${_f(_percentile(ratings, 0.10), width: 7)}  p50=${_f(_percentile(ratings, 0.50), width: 7)}"
        "  p90=${_f(_percentile(ratings, 0.90), width: 7)}  p99=${_f(_percentile(ratings, 0.99), width: 7)}"
        "  p99-p50=${_f(_percentile(ratings, 0.99) - _percentile(ratings, 0.50), width: 6)}",
      );
    }
  }
  buf.writeln("");
}

void _writeLinkTables(
  StringBuffer buf, {
  required List<_GroupData> groups,
  required Map<String, List<_Pt>> pairsA,
  required Map<String, List<_Pt>> pairsB,
  required int minPairN,
  required int reps,
  required Random rng,
}) {
  final keys = <String>{...pairsA.keys, ...pairsB.keys}.toList()..sort();

  String pairLabel(String key) {
    final parts = key.split("|");
    return "${groups[int.parse(parts[1])].label} vs ${groups[int.parse(parts[0])].label}";
  }

  buf.writeln("1. CROSS-DIVISION BRIDGE (y = second group's rating, x = first group's; label reads 'y vs x')");
  buf.writeln("   shift = mean(y - x). slopes: OLS y|x and the y|x slope implied by regressing x on y (brackets for the true");
  buf.writeln("   slope). lambda = sd_true(y)/sd_true(x) with 95% CI. off@ref = predicted y - x at the pooled mean x.");
  buf.writeln("   Interpretation: lambda ~ 1 means the same unit in both divisions; off@ref is the datum difference at a");
  buf.writeln("   shooter of reference strength, in log units (exp() gives a performance ratio).");

  final fitsA = <String, _FitCi>{};
  final fitsB = <String, _FitCi>{};
  final refs = <String, double>{};

  for (final key in keys) {
    final a = pairsA[key] ?? [];
    final b = pairsB[key] ?? [];
    final pooled = [...a, ...b];
    if (pooled.isEmpty) {
      continue;
    }
    refs[key] = _mean(pooled.map((p) => p.x));
  }

  for (final (label, pairs, fits) in [("A", pairsA, fitsA), ("B", pairsB, fitsB)]) {
    buf.writeln("  Window $label");
    var any = false;
    for (final key in keys) {
      final pts = pairs[key] ?? [];
      if (pts.length < minPairN) {
        continue;
      }
      final r = _fitWithCi(pts, refs[key], reps, rng);
      if (r == null) {
        continue;
      }
      fits[key] = r;
      any = true;
      final f = r.fit;
      buf.writeln(
        "    ${pairLabel(key).padRight(40)} n=${f.n.toString().padLeft(4)}"
        "  shift=${_f(f.shift, width: 7, sign: true)}"
        "  slopes ${_f(f.olsYOnX, digits: 2)}..${_f(f.olsXOnY, digits: 2)}"
        "  lambda=${_f(f.lambda, digits: 2)} ${_range(r.lambdaLo, r.lambdaHi, digits: 2)}"
        "  r*=${_f(f.disattenuatedR, digits: 2)}"
        "  off@ref=${_f(f.offsetAtRef, sign: true)} ${_range(r.offsetLo, r.offsetHi, sign: true)}",
      );
    }
    if (!any) {
      buf.writeln("    (no group pair reached n >= $minPairN)");
    }
  }
  buf.writeln("");

  buf.writeln("2b. STABILITY OF THE BRIDGE (B minus A, same x reference in both windows)");
  buf.writeln("    z uses the combined bootstrap SE, treating the windows as independent. Windows share shooters, so");
  buf.writeln("    this overstates the uncertainty slightly. |z| < 2 on both columns means the link held.");
  var anyStab = false;
  for (final key in keys) {
    final a = fitsA[key];
    final b = fitsB[key];
    if (a == null || b == null) {
      continue;
    }
    anyStab = true;
    final dLambda = (b.fit.lambda != null && a.fit.lambda != null) ? b.fit.lambda! - a.fit.lambda! : null;
    final seLambda = (a.lambdaSe != null && b.lambdaSe != null) ? sqrt(a.lambdaSe! * a.lambdaSe! + b.lambdaSe! * b.lambdaSe!) : null;
    final dOff = (b.fit.offsetAtRef != null && a.fit.offsetAtRef != null) ? b.fit.offsetAtRef! - a.fit.offsetAtRef! : null;
    final seOff = (a.offsetSe != null && b.offsetSe != null) ? sqrt(a.offsetSe! * a.offsetSe! + b.offsetSe! * b.offsetSe!) : null;
    buf.writeln(
      "    ${pairLabel(key).padRight(40)}"
      "  d_lambda=${_f(dLambda, digits: 2, sign: true)} (z=${_f(dLambda != null && seLambda != null ? dLambda / seLambda : null, digits: 1)})"
      "  d_off@ref=${_f(dOff, sign: true)} (z=${_f(dOff != null && seOff != null ? dOff / seOff : null, digits: 1)})",
    );
  }
  if (!anyStab) {
    buf.writeln("    (no group pair reached n >= $minPairN in both windows)");
  }
  buf.writeln("");
}

void _writeTemporalStability(
  StringBuffer buf, {
  required List<_GroupData> groups,
  required Map<int, _Snap> snapA,
  required Map<int, _Snap> snapB,
  required int minPairN,
  required int reps,
  required Random rng,
}) {
  buf.writeln("2a. SAME-GROUP DRIFT (shooters qualifying in both windows; x = window A rating, y = window B rating)");
  buf.writeln("    shift = mean(B - A): drift of the group's datum plus average skill change of the survivors.");
  buf.writeln("    lambda = sd_true(B)/sd_true(A): did the group's scale expand or compress?");
  buf.writeln("    r* is the disattenuated A-to-B correlation; it falls below 1 from real skill change.");
  buf.writeln("    Survivors are not a random sample of window A: leavers are dropped.");
  var any = false;
  for (final g in groups) {
    final pts = <_Pt>[];
    for (final r in g.ratings) {
      final a = snapA[r.id];
      final b = snapB[r.id];
      if (a == null || b == null) {
        continue;
      }
      pts.add(_Pt(
        x: a.rating,
        y: b.rating,
        vx: a.variance,
        vy: b.variance,
        person: "${r.firstName} ${r.lastName} ${r.memberNumber}",
      ));
    }
    if (pts.length < minPairN) {
      continue;
    }
    final xRef = _mean(pts.map((p) => p.x));
    final r = _fitWithCi(pts, xRef, reps, rng);
    if (r == null) {
      continue;
    }
    any = true;
    final f = r.fit;
    buf.writeln(
      "    ${g.label.padRight(24)} n=${f.n.toString().padLeft(5)}"
      "  shift=${_f(f.shift, width: 7, sign: true)} ${_range(r.shiftLo, r.shiftHi, sign: true)}"
      "  lambda=${_f(f.lambda, digits: 2)} ${_range(r.lambdaLo, r.lambdaHi, digits: 2)}"
      "  r*=${_f(f.disattenuatedR, digits: 2)}",
    );
  }
  if (!any) {
    buf.writeln("    (no group reached n >= $minPairN in both windows)");
  }
  buf.writeln("");
}

void _writePointsCsv(
  String path,
  List<_GroupData> groups,
  Map<String, List<_Pt>> pairsA,
  Map<String, List<_Pt>> pairsB,
) {
  final out = StringBuffer("window,groupX,groupY,person,x,y,vx,vy\n");
  for (final (label, pairs) in [("A", pairsA), ("B", pairsB)]) {
    for (final entry in pairs.entries) {
      final parts = entry.key.split("|");
      final gx = groups[int.parse(parts[0])].label;
      final gy = groups[int.parse(parts[1])].label;
      for (final p in entry.value) {
        final person = p.person.replaceAll(RegExp(r'[",]'), "");
        out.writeln("$label,$gx,$gy,$person,${p.x},${p.y},${p.vx},${p.vy}");
      }
    }
  }
  File(path).writeAsStringSync(out.toString());
}
