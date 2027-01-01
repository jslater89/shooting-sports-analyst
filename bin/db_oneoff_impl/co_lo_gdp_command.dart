/*
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */

/// State CO vs LO heat against state GDP per capita.
///
/// Shooters are bucketed from unique matches in the per-division LO and CO
/// groups. If the recent window is only one division, that division wins,
/// so someone with more lifetime CO matches who has shot only LO lately
/// counts as LO. Otherwise the lifetime majority wins. Remaining ties are
/// dropped from both heats.
///
/// Heat is the aged LOCO display rating (one scale for both divisions),
/// summarized per state as the median, 75th percentile, and 90th percentile.
/// The map is colored by LO p75 minus CO p75.
///
/// GDP is BEA nominal GDP per capita for 2025, not total GDP. Total GDP is
/// reported only as a size control. DC is included and also dropped in a
/// second correlation pass, because its per-capita GDP is not comparable
/// to a state's.
///
/// Launch: dart run bin/db_oneoffs.dart CLG [recentMonths] [minPerSide] [minStages] [svgPath]

import "dart:io";
import "dart:math";

import "package:collection/collection.dart";
import "package:dart_console/dart_console.dart";
import "package:isar_community/isar.dart";
import "package:shooting_sports_analyst/console/labeled_progress_bar.dart";
import "package:shooting_sports_analyst/console/repl.dart";
import "package:shooting_sports_analyst/data/database/analyst_database.dart";
import "package:shooting_sports_analyst/data/database/match/rating_project_database.dart";
import "package:shooting_sports_analyst/data/database/schema/ratings.dart";
import "package:shooting_sports_analyst/data/database/schema/ratings/db_rating_event.dart";
import "package:shooting_sports_analyst/data/location_normalizer.dart";
import "package:shooting_sports_analyst/data/ranking/deduplication/shooter_deduplicator.dart";
import "package:shooting_sports_analyst/data/ranking/raters/latentlog/latent_log_rater.dart";
import "package:shooting_sports_analyst/data/ranking/raters/latentlog/latent_log_rating.dart";

import "base.dart";

const String kDefaultLlrProjectName = "L2s Main LLR";
const String kLoGroupUuid = "uspsa-limited-optics";
const String kCoGroupUuid = "uspsa-carryoptics";
const String kLoCoGroupUuid = "uspsa-lo-co";
const int kDefaultRecentMonths = 24;
const int kDefaultMinPerSide = 8;
const int kDefaultMinStages = 20;
const String kDefaultSvgPath = "research/co-lo-gdp/co-lo-heat-vs-gdp.svg";
const String kMapAssetPath = "assets/images/us-states-map.svg";
const List<int> kSensitivityMins = [5, 8, 15];

class CoLoGdpCommand extends DbOneoffCommand {
  CoLoGdpCommand(AnalystDatabase db) : super(db);

  @override
  final String key = "CLG";

  @override
  final String title = "CO/LO Heat vs State GDP";

  @override
  String? get description =>
      "State LO vs CO heat on the LOCO scale, against 2025 GDP per capita.";

  @override
  List<MenuArgument> get arguments => [
        IntMenuArgument(
          label: "Recent months",
          required: false,
          defaultValue: kDefaultRecentMonths,
          description: "Window that breaks a lifetime LO/CO tie and marks a shooter active.",
        ),
        IntMenuArgument(
          label: "Min per side",
          required: false,
          defaultValue: kDefaultMinPerSide,
          description: "Minimum bucketed shooters on each side for a state to enter the map and the primary correlation.",
        ),
        IntMenuArgument(
          label: "Min stages",
          required: false,
          defaultValue: kDefaultMinStages,
          description: "Minimum LOCO lengthInStages. Use 0 to keep everyone.",
        ),
        StringMenuArgument(
          label: "SVG path",
          required: false,
          defaultValue: kDefaultSvgPath,
          description: "Where to write the colored state map. A CSV is written beside it.",
        ),
      ];

  @override
  Future<void> executor(Console console, List<MenuArgumentValue> arguments) async {
    final recentMonths = arguments
            .firstWhereOrNull((a) => a.argument.label == "Recent months")
            ?.getAs<int>() ??
        kDefaultRecentMonths;
    final minPerSide = arguments
            .firstWhereOrNull((a) => a.argument.label == "Min per side")
            ?.getAs<int>() ??
        kDefaultMinPerSide;
    final minStages = arguments
            .firstWhereOrNull((a) => a.argument.label == "Min stages")
            ?.getAs<int>() ??
        kDefaultMinStages;
    final svgPath = arguments
            .firstWhereOrNull((a) => a.argument.label == "SVG path")
            ?.getAs<String>() ??
        kDefaultSvgPath;
    await _run(
      db,
      console,
      projectName: kDefaultLlrProjectName,
      recentMonths: recentMonths,
      minPerSide: minPerSide,
      minStages: minStages,
      svgPath: svgPath,
    );
  }
}

/// BEA nominal GDP, calendar year 2025. Per capita is current dollars.
/// Total is millions of dollars. Source: BEA state GDP, as tabulated for 2025.
const Map<String, ({String name, int perCapita, int totalMillions})> kStateGdp2025 = {
  "AL": (name: "Alabama", perCapita: 65694, totalMillions: 341154),
  "AK": (name: "Alaska", perCapita: 101742, totalMillions: 75012),
  "AZ": (name: "Arizona", perCapita: 78463, totalMillions: 598189),
  "AR": (name: "Arkansas", perCapita: 63703, totalMillions: 198422),
  "CA": (name: "California", perCapita: 108012, totalMillions: 4250841),
  "CO": (name: "Colorado", perCapita: 97184, totalMillions: 584324),
  "CT": (name: "Connecticut", perCapita: 102062, totalMillions: 376455),
  "DE": (name: "Delaware", perCapita: 110588, totalMillions: 117218),
  "DC": (name: "District of Columbia", perCapita: 277689, totalMillions: 192618),
  "FL": (name: "Florida", perCapita: 78195, totalMillions: 1834641),
  "GA": (name: "Georgia", perCapita: 81823, totalMillions: 924829),
  "HI": (name: "Hawaii", perCapita: 86967, totalMillions: 124608),
  "ID": (name: "Idaho", perCapita: 66784, totalMillions: 135553),
  "IL": (name: "Illinois", perCapita: 94503, totalMillions: 1201996),
  "IN": (name: "Indiana", perCapita: 78188, totalMillions: 545234),
  "IA": (name: "Iowa", perCapita: 85570, totalMillions: 277110),
  "KS": (name: "Kansas", perCapita: 81075, totalMillions: 241378),
  "KY": (name: "Kentucky", perCapita: 66617, totalMillions: 306897),
  "LA": (name: "Louisiana", perCapita: 73639, totalMillions: 340080),
  "ME": (name: "Maine", perCapita: 72688, totalMillions: 102844),
  "MD": (name: "Maryland", perCapita: 90680, totalMillions: 568140),
  "MA": (name: "Massachusetts", perCapita: 114635, totalMillions: 820105),
  "MI": (name: "Michigan", perCapita: 72085, totalMillions: 730068),
  "MN": (name: "Minnesota", perCapita: 91154, totalMillions: 531465),
  "MS": (name: "Mississippi", perCapita: 55877, totalMillions: 165069),
  "MO": (name: "Missouri", perCapita: 74710, totalMillions: 468470),
  "MT": (name: "Montana", perCapita: 71947, totalMillions: 82358),
  "NE": (name: "Nebraska", perCapita: 98153, totalMillions: 198073),
  "NV": (name: "Nevada", perCapita: 85752, totalMillions: 281454),
  "NH": (name: "New Hampshire", perCapita: 88688, totalMillions: 125523),
  "NJ": (name: "New Jersey", perCapita: 92915, totalMillions: 887175),
  "NM": (name: "New Mexico", perCapita: 71879, totalMillions: 152779),
  "NY": (name: "New York", perCapita: 123369, totalMillions: 2467674),
  "NC": (name: "North Carolina", perCapita: 79815, totalMillions: 893763),
  "ND": (name: "North Dakota", perCapita: 102436, totalMillions: 81883),
  "OH": (name: "Ohio", perCapita: 81239, totalMillions: 966780),
  "OK": (name: "Oklahoma", perCapita: 66554, totalMillions: 274421),
  "OR": (name: "Oregon", perCapita: 80225, totalMillions: 342850),
  "PA": (name: "Pennsylvania", perCapita: 80895, totalMillions: 1056446),
  "RI": (name: "Rhode Island", perCapita: 75329, totalMillions: 83956),
  "SC": (name: "South Carolina", perCapita: 68009, totalMillions: 378831),
  "SD": (name: "South Dakota", perCapita: 86248, totalMillions: 80650),
  "TN": (name: "Tennessee", perCapita: 80630, totalMillions: 589818),
  "TX": (name: "Texas", perCapita: 91594, totalMillions: 2904428),
  "UT": (name: "Utah", perCapita: 89286, totalMillions: 315973),
  "VT": (name: "Vermont", perCapita: 75001, totalMillions: 48350),
  "VA": (name: "Virginia", perCapita: 89914, totalMillions: 798448),
  "WA": (name: "Washington", perCapita: 111860, totalMillions: 894990),
  "WV": (name: "West Virginia", perCapita: 61873, totalMillions: 109277),
  "WI": (name: "Wisconsin", perCapita: 79199, totalMillions: 473037),
  "WY": (name: "Wyoming", perCapita: 89379, totalMillions: 52622),
};

enum _Bucket { lo, co, both }

class _Person {
  DbShooterRating? lo;
  DbShooterRating? co;
  DbShooterRating? loco;
  int totalLo = 0;
  int totalCo = 0;
  int recentLo = 0;
  int recentCo = 0;
}

class _StateRow {
  _StateRow(this.code);

  final String code;
  final List<double> loRatings = [];
  final List<double> coRatings = [];

  String get name => kStateGdp2025[code]?.name ?? code;
  int get gdpPerCapita => kStateGdp2025[code]?.perCapita ?? 0;
  int get gdpTotalMillions => kStateGdp2025[code]?.totalMillions ?? 0;
  int get nLo => loRatings.length;
  int get nCo => coRatings.length;

  double get loShare {
    final n = nLo + nCo;
    if (n == 0) {
      return double.nan;
    }
    return nLo / n;
  }

  bool meets(int minPerSide) => nLo >= minPerSide && nCo >= minPerSide;

  double medianLo() => _percentile(loRatings, 0.5);
  double medianCo() => _percentile(coRatings, 0.5);
  double p75Lo() => _percentile(loRatings, 0.75);
  double p75Co() => _percentile(coRatings, 0.75);
  double p90Lo() => _percentile(loRatings, 0.90);
  double p90Co() => _percentile(coRatings, 0.90);

  double gapMedian() => medianLo() - medianCo();
  double gapP75() => p75Lo() - p75Co();
  double gapP90() => p90Lo() - p90Co();
}

class _Sample {
  _Sample()
      : states = {
          for (final code in kStateGdp2025.keys) code: _StateRow(code),
        };

  final Map<String, _StateRow> states;
  final List<double> nationalLo = [];
  final List<double> nationalCo = [];
  int countedLo = 0;
  int countedCo = 0;
  int tiebreakLo = 0;
  int tiebreakCo = 0;
  int bothTies = 0;
  int recentOverrideLo = 0;
  int recentOverrideCo = 0;
  int noLoco = 0;
  int lowStages = 0;
  int noState = 0;
  int inactive = 0;
  int noNumbers = 0;
}

Future<void> _run(
  AnalystDatabase db,
  Console console, {
  required String projectName,
  required int recentMonths,
  required int minPerSide,
  required int minStages,
  required String svgPath,
}) async {
  final project = await db.getRatingProjectByName(projectName);
  if (project == null) {
    console.print("Rating project not found: $projectName");
    return;
  }
  if (!project.dbGroups.isLoaded) {
    await project.dbGroups.load();
  }

  final algorithm = project.settings.algorithm;
  if (algorithm is! LatentLogRater) {
    console.print("Project $projectName is not a Latent Log project.");
    return;
  }
  final rater = algorithm;

  RatingGroup? groupByUuid(String uuid) =>
      project.groups.firstWhereOrNull((g) => g.uuid == uuid);
  final loGroup = groupByUuid(kLoGroupUuid);
  final coGroup = groupByUuid(kCoGroupUuid);
  final locoGroup = groupByUuid(kLoCoGroupUuid);
  if (loGroup == null || coGroup == null || locoGroup == null) {
    console.print(
      "Missing groups on $projectName "
      "(need $kLoGroupUuid, $kCoGroupUuid, $kLoCoGroupUuid).",
    );
    return;
  }

  List<DbShooterRating>? load(RatingGroup group) {
    final res = project.getRatingsSync(group);
    if (res.isErr()) {
      return null;
    }
    return res.unwrap();
  }

  final loRatings = load(loGroup);
  final coRatings = load(coGroup);
  final locoRatings = load(locoGroup);
  if (loRatings == null || coRatings == null || locoRatings == null) {
    console.print("Failed to load LO, CO, or LOCO ratings.");
    return;
  }

  final cutoff = DateTime.now().subtract(Duration(days: (recentMonths * 30.4375).round()));
  final index = _PersonIdIndex();
  for (final rating in [...loRatings, ...coRatings, ...locoRatings]) {
    index.idFor(rating);
  }

  final people = <int, _Person>{};
  void attach(DbShooterRating rating, void Function(_Person person) set) {
    final id = index.rootFor(rating);
    final person = people.putIfAbsent(id, () => _Person());
    set(person);
  }

  for (final rating in loRatings) {
    attach(rating, (person) => person.lo = _prefer(person.lo, rating));
  }
  for (final rating in coRatings) {
    attach(rating, (person) => person.co = _prefer(person.co, rating));
  }
  for (final rating in locoRatings) {
    attach(rating, (person) => person.loco = _prefer(person.loco, rating));
  }

  final active = people.values.where((person) => _isActive(person, cutoff)).toList();
  final bar = LabeledProgressBar(
    maxValue: max(1, active.length),
    initialLabel: "Counting LO/CO matches: 0/${active.length}",
  );
  for (var i = 0; i < active.length; i++) {
    final person = active[i];
    if (i % 250 == 0 || i == active.length - 1) {
      bar.tick("Counting LO/CO matches: ${i + 1}/${active.length}");
    }
    final lo = person.lo;
    if (lo != null) {
      final counts = _matchCounts(lo, cutoff);
      person.totalLo = counts.$1;
      person.recentLo = counts.$2;
    }
    final co = person.co;
    if (co != null) {
      final counts = _matchCounts(co, cutoff);
      person.totalCo = counts.$1;
      person.recentCo = counts.$2;
    }
  }
  bar.complete();

  final primary = _collectSample(
    people: people.values,
    rater: rater,
    cutoff: cutoff,
    minStages: minStages,
    recentExclusiveWins: true,
    alreadyInactive: people.length - active.length,
  );
  final states = primary.states;
  final nationalLo = primary.nationalLo;
  final nationalCo = primary.nationalCo;
  final countedLo = primary.countedLo;
  final countedCo = primary.countedCo;
  final tiebreakLo = primary.tiebreakLo;
  final tiebreakCo = primary.tiebreakCo;
  final bothTies = primary.bothTies;
  final noLoco = primary.noLoco;
  final lowStages = primary.lowStages;
  final noState = primary.noState;
  final inactive = primary.inactive;
  final noNumbers = primary.noNumbers;

  final included = states.values.where((row) => row.meets(minPerSide)).toList()
    ..sort((a, b) => a.gapP75().compareTo(b.gapP75()));
  final partial = states.values
      .where((row) => (row.nLo + row.nCo) > 0 && !row.meets(minPerSide))
      .toList()
    ..sort((a, b) => a.gdpPerCapita.compareTo(b.gdpPerCapita));

  final buf = StringBuffer();
  buf.writeln("=== CO/LO Heat vs State GDP ===");
  buf.writeln("Project: $projectName");
  buf.writeln("Strength: aged LOCO display rating ($kLoCoGroupUuid)");
  buf.writeln("Identity: allPossibleMemberNumbers, normalized");
  buf.writeln(
    "Bucket: an exclusive recent division wins, including switchers whose "
    "lifetime matches favor the other side. Mixed recent activity uses the "
    "lifetime majority. The window is "
    "${cutoff.toIso8601String().substring(0, 10)} through today, about $recentMonths months. "
    "Still tied: dropped.",
  );
  buf.writeln(
    "Active: at least one LO or CO match in that window. "
    "Min LOCO stages: $minStages. Min per side for the map and primary test: $minPerSide.",
  );
  buf.writeln(
    "Heat: median, p75, and p90 of those ratings. "
    "Map color is LO p75 minus CO p75 (blue = LO hotter, red = CO hotter).",
  );
  buf.writeln(
    "GDP: BEA nominal GDP per capita, 2025. "
    "The thesis is about richer and poorer states, so per capita is the test. "
    "Total GDP is a size control. Each qualifying state is one point.",
  );
  buf.writeln("");
  buf.writeln(
    "Rosters: LO ${loRatings.length}  CO ${coRatings.length}  LOCO ${locoRatings.length}  "
    "people ${people.length}",
  );
  buf.writeln(
    "In the heat sample: LO $countedLo  CO $countedCo  "
    "recent tiebreak LO $tiebreakLo  CO $tiebreakCo  "
    "unresolved ties $bothTies",
  );
  buf.writeln(
    "In the heat sample, switched onto the recent division over a lifetime majority: "
    "to LO ${primary.recentOverrideLo}  to CO ${primary.recentOverrideCo}",
  );
  buf.writeln(
    "Dropped: inactive ${inactive}  no LOCO row $noLoco  "
    "under $minStages stages $lowStages  no US state $noState  "
    "no member number $noNumbers",
  );
  buf.writeln(
    "National LO  n=$countedLo  median ${_fmt(_percentile(nationalLo, 0.5))}  "
    "p75 ${_fmt(_percentile(nationalLo, 0.75))}  p90 ${_fmt(_percentile(nationalLo, 0.90))}",
  );
  buf.writeln(
    "National CO  n=$countedCo  median ${_fmt(_percentile(nationalCo, 0.5))}  "
    "p75 ${_fmt(_percentile(nationalCo, 0.75))}  p90 ${_fmt(_percentile(nationalCo, 0.90))}",
  );
  buf.writeln(
    "National gap (LO − CO)  median ${_fmtSigned(_percentile(nationalLo, 0.5) - _percentile(nationalCo, 0.5))}  "
    "p75 ${_fmtSigned(_percentile(nationalLo, 0.75) - _percentile(nationalCo, 0.75))}  "
    "p90 ${_fmtSigned(_percentile(nationalLo, 0.90) - _percentile(nationalCo, 0.90))}",
  );
  buf.writeln("");
  buf.writeln("Qualifying states: ${included.length}. Positive gap means LO is hotter.");
  buf.writeln("");
  _writeTable(buf, included);
  buf.writeln("");
  _writeCorrelations(buf, "Primary (n >= $minPerSide)", included);
  final noDc = included.where((row) => row.code != "DC").toList();
  if (noDc.length != included.length) {
    _writeCorrelations(buf, "DC excluded", noDc);
  }
  else {
    buf.writeln("DC did not meet the minimum, so the primary test already excludes it.");
  }
  buf.writeln("");
  buf.writeln("Sensitivity, Spearman of GDP per capita vs LO p75 − CO p75:");
  final mins = {...kSensitivityMins, minPerSide}.toList()..sort();
  for (final minN in mins) {
    final rows = states.values.where((row) => row.meets(minN)).toList();
    final rowsNoDc = rows.where((row) => row.code != "DC").toList();
    final withDc = _spearman(
      [for (final row in rows) row.gdpPerCapita.toDouble()],
      [for (final row in rows) row.gapP75()],
    );
    final withoutDc = _spearman(
      [for (final row in rowsNoDc) row.gdpPerCapita.toDouble()],
      [for (final row in rowsNoDc) row.gapP75()],
    );
    buf.writeln(
      "  min $minN  states ${rows.length}  spearman ${_fmtCorr(withDc)}  "
      "ex-DC states ${rowsNoDc.length}  spearman ${_fmtCorr(withoutDc)}",
    );
  }
  buf.writeln("");
  _writeQuartiles(buf, noDc);
  buf.writeln("");
  if (partial.isEmpty) {
    buf.writeln("Every state with shooters met the minimum on both sides.");
  }
  else {
    buf.writeln("States with shooters but below $minPerSide on at least one side:");
    for (final row in partial) {
      buf.writeln(
        "  ${row.code}  ${row.name.padRight(22)}  "
        "GDP/cap ${_dollars(row.gdpPerCapita)}  "
        "nLO ${row.nLo.toString().padLeft(4)}  nCO ${row.nCo.toString().padLeft(4)}",
      );
    }
  }

  final csvPath = _csvPathFor(svgPath);
  final mapError = _writeMap(
    svgPath: svgPath,
    states: states,
    minPerSide: minPerSide,
  );
  _writeCsv(csvPath, states.values.toList(), minPerSide);
  buf.writeln("");
  if (mapError != null) {
    buf.writeln("Map not written: $mapError");
  }
  else {
    buf.writeln("Map: $svgPath");
  }
  buf.writeln("CSV: $csvPath");
  console.print(buf.toString());
}

void _writeTable(StringBuffer buf, List<_StateRow> rows) {
  if (rows.isEmpty) {
    buf.writeln("No state met the minimum on both sides.");
    return;
  }
  const codeW = 4;
  const gdpW = 10;
  const nW = 5;
  const numW = 8;
  String cell(String text, int width) => text.padLeft(width);
  buf.writeln(
    "${cell("St", codeW)}"
    "${cell("GDP/cap", gdpW)}"
    "${cell("nLO", nW)}"
    "${cell("nCO", nW)}"
    "${cell("medLO", numW)}"
    "${cell("medCO", numW)}"
    "${cell("gapMed", numW)}"
    "${cell("p75LO", numW)}"
    "${cell("p75CO", numW)}"
    "${cell("gap75", numW)}"
    "${cell("p90LO", numW)}"
    "${cell("p90CO", numW)}"
    "${cell("gap90", numW)}"
    "${cell("LOpct", numW)}",
  );
  for (final row in rows) {
    buf.writeln(
      "${cell(row.code, codeW)}"
      "${cell(_dollars(row.gdpPerCapita), gdpW)}"
      "${cell("${row.nLo}", nW)}"
      "${cell("${row.nCo}", nW)}"
      "${cell(_fmt(row.medianLo()), numW)}"
      "${cell(_fmt(row.medianCo()), numW)}"
      "${cell(_fmtSigned(row.gapMedian()), numW)}"
      "${cell(_fmt(row.p75Lo()), numW)}"
      "${cell(_fmt(row.p75Co()), numW)}"
      "${cell(_fmtSigned(row.gapP75()), numW)}"
      "${cell(_fmt(row.p90Lo()), numW)}"
      "${cell(_fmt(row.p90Co()), numW)}"
      "${cell(_fmtSigned(row.gapP90()), numW)}"
      "${cell(_pct(row.loShare), numW)}",
    );
  }
}

void _writeCorrelations(StringBuffer buf, String title, List<_StateRow> rows) {
  buf.writeln("--- $title ---");
  if (rows.length < 5) {
    buf.writeln("  ${rows.length} states, too few to correlate.");
    return;
  }
  void line(String label, double Function(_StateRow row) y) {
    final usable = rows.where((row) => !y(row).isNaN).toList();
    final spearman = _spearman(
      [for (final row in usable) row.gdpPerCapita.toDouble()],
      [for (final row in usable) y(row)],
    );
    final pearson = _pearson(
      [for (final row in usable) row.gdpPerCapita.toDouble()],
      [for (final row in usable) y(row)],
    );
    final size = _spearman(
      [for (final row in usable) row.gdpTotalMillions.toDouble()],
      [for (final row in usable) y(row)],
    );
    buf.writeln(
      "  ${label.padRight(22)}  n=${usable.length.toString().padLeft(2)}  "
      "spearman ${_fmtCorr(spearman)}  "
      "pearson ${pearson.toStringAsFixed(3).padLeft(7)}  "
      "vs total GDP ${_fmtCorr(size)}",
    );
  }

  buf.writeln("  Thesis: GDP/cap vs (LO − CO) should be positive if LO is hotter in richer states.");
  line("GDP vs gap p75", (row) => row.gapP75());
  line("GDP vs gap median", (row) => row.gapMedian());
  line("GDP vs gap p90", (row) => row.gapP90());
  line("GDP vs LO p75", (row) => row.p75Lo());
  line("GDP vs CO p75", (row) => row.p75Co());
  line("GDP vs LO share", (row) => row.loShare);
}

void _writeQuartiles(StringBuffer buf, List<_StateRow> rows) {
  buf.writeln("--- GDP/cap quartiles, equal state counts, DC omitted ---");
  if (rows.length < 8) {
    buf.writeln("  ${rows.length} states, quartiles skipped.");
    return;
  }
  final sorted = [...rows]..sort((a, b) => a.gdpPerCapita.compareTo(b.gdpPerCapita));
  final n = sorted.length;
  final edges = [0, n ~/ 4, n ~/ 2, (3 * n) ~/ 4, n];
  const labels = ["Q1 poorest", "Q2", "Q3", "Q4 richest"];
  for (var q = 0; q < 4; q++) {
    final slice = sorted.sublist(edges[q], edges[q + 1]);
    if (slice.isEmpty) {
      continue;
    }
    final gap75 = slice.map((row) => row.gapP75()).average;
    final gapMed = slice.map((row) => row.gapMedian()).average;
    final lo = slice.map((row) => row.p75Lo()).average;
    final co = slice.map((row) => row.p75Co()).average;
    final share = slice.map((row) => row.loShare).average;
    final low = slice.first;
    final high = slice.last;
    buf.writeln(
      "  ${labels[q].padRight(12)}  ${slice.length.toString().padLeft(2)} states  "
      "${low.code} ${_dollars(low.gdpPerCapita)} – ${high.code} ${_dollars(high.gdpPerCapita)}  "
      "mean gap75 ${_fmtSigned(gap75)}  gapMed ${_fmtSigned(gapMed)}  "
      "LO p75 ${_fmt(lo)}  CO p75 ${_fmt(co)}  LO share ${_pct(share)}",
    );
  }
}

String? _writeMap({
  required String svgPath,
  required Map<String, _StateRow> states,
  required int minPerSide,
}) {
  final asset = File(kMapAssetPath);
  if (!asset.existsSync()) {
    return "missing $kMapAssetPath";
  }
  var svg = asset.readAsStringSync();
  final included = states.values.where((row) => row.meets(minPerSide)).toList();
  var maxAbs = 0.0;
  for (final row in included) {
    maxAbs = max(maxAbs, row.gapP75().abs());
  }
  if (maxAbs == 0) {
    maxAbs = 1;
  }

  for (final entry in states.entries) {
    final code = entry.key;
    final row = entry.value;
    final id = code.toLowerCase();
    final hasSample = row.meets(minPerSide);
    final color = hasSample ? _gapColor(row.gapP75(), maxAbs) : "#D0D0D0";
    svg = svg.replaceFirst(
      'id="$id" class="$id" fill="#D0D0D0"',
      'id="$id" class="$id" fill="$color"',
    );
    final caption = hasSample
        ? "${row.name}: LO p75 ${_fmt(row.p75Lo())} (n=${row.nLo}), "
            "CO p75 ${_fmt(row.p75Co())} (n=${row.nCo}), "
            "gap ${_fmtSigned(row.gapP75())}, "
            "GDP/cap ${_dollars(row.gdpPerCapita)}"
        : "${row.name}: below $minPerSide shooters on a side "
            "(LO n=${row.nLo}, CO n=${row.nCo}), "
            "GDP/cap ${_dollars(row.gdpPerCapita)}";
    svg = svg.replaceAll("<title>${row.name}</title>", "<title>${_xml(caption)}</title>");
  }

  svg = svg.replaceFirst(
    '<svg xmlns="http://www.w3.org/2000/svg" width="959" height="593">',
    '<svg xmlns="http://www.w3.org/2000/svg" width="959" height="680">',
  );
  final legend = _legendSvg(maxAbs, minPerSide);
  svg = svg.replaceFirst("</svg>", "$legend\n</svg>");

  final out = File(svgPath);
  out.parent.createSync(recursive: true);
  out.writeAsStringSync(svg);
  return null;
}

String _legendSvg(double maxAbs, int minPerSide) {
  final buf = StringBuffer();
  buf.writeln('<g id="legend" font-family="DejaVu Sans, sans-serif" font-size="13">');
  buf.writeln('<rect x="0" y="593" width="959" height="87" fill="#ffffff"/>');
  buf.writeln(
    '<text x="16" y="614">LO p75 minus CO p75 on the LOCO scale. '
    'Blue: LO hotter. Red: CO hotter. Uncolored: under $minPerSide shooters on a side.</text>',
  );
  const swatches = 11;
  const left = 16.0;
  const width = 28.0;
  for (var i = 0; i < swatches; i++) {
    final t = -1.0 + (2.0 * i / (swatches - 1));
    final color = _gapColor(t * maxAbs, maxAbs);
    final x = left + i * (width + 4);
    buf.writeln(
      '<rect x="${x.toStringAsFixed(1)}" y="626" width="$width" height="16" fill="$color" stroke="#888888" stroke-width="0.4"/>',
    );
  }
  buf.writeln(
    '<text x="16" y="658">CO hotter ${_fmtSigned(-maxAbs)}</text>',
  );
  buf.writeln(
    '<text x="430" y="658">even</text>',
  );
  buf.writeln(
    '<text x="820" y="658">LO hotter ${_fmtSigned(maxAbs)}</text>',
  );
  buf.writeln("</g>");
  return buf.toString();
}

void _writeCsv(String path, List<_StateRow> rows, int minPerSide) {
  final sorted = [...rows]..sort((a, b) => a.name.compareTo(b.name));
  final buf = StringBuffer();
  buf.writeln(
    "state_code,state_name,gdp_per_capita_2025,gdp_millions_2025,"
    "n_lo,n_co,median_lo,median_co,p75_lo,p75_co,p90_lo,p90_co,"
    "gap_median,gap_p75,gap_p90,lo_share,meets_min",
  );
  for (final row in sorted) {
    String num(double value) => value.isNaN ? "" : value.toStringAsFixed(4);
    buf.writeln(
      [
        row.code,
        '"${row.name.replaceAll('"', "'")}"',
        row.gdpPerCapita,
        row.gdpTotalMillions,
        row.nLo,
        row.nCo,
        num(row.medianLo()),
        num(row.medianCo()),
        num(row.p75Lo()),
        num(row.p75Co()),
        num(row.p90Lo()),
        num(row.p90Co()),
        num(row.gapMedian()),
        num(row.gapP75()),
        num(row.gapP90()),
        num(row.loShare),
        row.meets(minPerSide),
      ].join(","),
    );
  }
  final out = File(path);
  out.parent.createSync(recursive: true);
  out.writeAsStringSync(buf.toString());
}

String _csvPathFor(String svgPath) {
  if (svgPath.toLowerCase().endsWith(".svg")) {
    return "${svgPath.substring(0, svgPath.length - 4)}.csv";
  }
  return "$svgPath.csv";
}

(int, int) _matchCounts(DbShooterRating rating, DateTime cutoff) {
  if (rating.cachedLength <= 0) {
    return (0, 0);
  }
  final events = rating.events.filter().matchIdIsNotEmpty().distinctByMatchId().findAllSync();
  var total = 0;
  var recent = 0;
  for (final event in events) {
    if (event.matchId.isEmpty) {
      continue;
    }
    total++;
    if (!event.date.isBefore(cutoff)) {
      recent++;
    }
  }
  return (total, recent);
}

_Sample _collectSample({
  required Iterable<_Person> people,
  required LatentLogRater rater,
  required DateTime cutoff,
  required int minStages,
  required bool recentExclusiveWins,
  required int alreadyInactive,
}) {
  final sample = _Sample()..inactive = alreadyInactive;
  for (final person in people) {
    if (!_hasMemberNumber(person)) {
      sample.noNumbers++;
    }
    if (!_isActive(person, cutoff)) {
      continue;
    }
    if (person.recentLo + person.recentCo <= 0) {
      sample.inactive++;
      continue;
    }

    final bucket = _bucket(person, recentExclusiveWins: recentExclusiveWins);
    final lifetimeLo = person.totalLo > person.totalCo;
    final lifetimeCo = person.totalCo > person.totalLo;
    final lifetimeTie = person.totalLo == person.totalCo;
    final recentLoOnly = person.recentLo > 0 && person.recentCo == 0;
    final recentCoOnly = person.recentCo > 0 && person.recentLo == 0;
    if (bucket == _Bucket.both) {
      sample.bothTies++;
      continue;
    }
    if (lifetimeTie && bucket == _Bucket.lo) {
      sample.tiebreakLo++;
    }
    else if (lifetimeTie && bucket == _Bucket.co) {
      sample.tiebreakCo++;
    }

    final loco = person.loco;
    if (loco == null) {
      sample.noLoco++;
      continue;
    }
    if (minStages > 0 && _lengthInStages(loco) < minStages) {
      sample.lowStages++;
      continue;
    }
    final state = _stateFor(person);
    if (state == null || !sample.states.containsKey(state)) {
      sample.noState++;
      continue;
    }

    final rating = LatentLogRating.wrapDbRatingWithSettings(rater, loco).displayAgedRating;
    final row = sample.states[state]!;
    if (bucket == _Bucket.lo) {
      row.loRatings.add(rating);
      sample.nationalLo.add(rating);
      sample.countedLo++;
    }
    else {
      row.coRatings.add(rating);
      sample.nationalCo.add(rating);
      sample.countedCo++;
    }
    if (recentExclusiveWins) {
      if (lifetimeCo && recentLoOnly && bucket == _Bucket.lo) {
        sample.recentOverrideLo++;
      }
      else if (lifetimeLo && recentCoOnly && bucket == _Bucket.co) {
        sample.recentOverrideCo++;
      }
    }
    else if (lifetimeLo && recentCoOnly) {
      sample.recentOverrideLo++;
    }
    else if (lifetimeCo && recentLoOnly) {
      sample.recentOverrideCo++;
    }
  }
  return sample;
}

_Bucket _bucket(_Person person, {required bool recentExclusiveWins}) {
  final recentLoOnly = person.recentLo > 0 && person.recentCo == 0;
  final recentCoOnly = person.recentCo > 0 && person.recentLo == 0;
  if (recentExclusiveWins) {
    if (recentLoOnly) {
      return _Bucket.lo;
    }
    if (recentCoOnly) {
      return _Bucket.co;
    }
  }
  if (person.totalLo > person.totalCo) {
    return _Bucket.lo;
  }
  if (person.totalCo > person.totalLo) {
    return _Bucket.co;
  }
  if (person.recentLo > person.recentCo) {
    return _Bucket.lo;
  }
  if (person.recentCo > person.recentLo) {
    return _Bucket.co;
  }
  return _Bucket.both;
}

bool _hasMemberNumber(_Person person) {
  for (final rating in [person.lo, person.co, person.loco]) {
    if (rating != null && _numberKeys(rating).isNotEmpty) {
      return true;
    }
  }
  return false;
}

int _lengthInStages(DbShooterRating rating) {
  if (rating.intData.length <= 2) {
    return 0;
  }
  return LatentLogRating.getLengthInStages(rating);
}

bool _isActive(_Person person, DateTime cutoff) {
  final dates = <DateTime>[
    if (person.lo != null) person.lo!.lastSeen,
    if (person.co != null) person.co!.lastSeen,
    if (person.loco != null) person.loco!.lastSeen,
  ];
  for (final date in dates) {
    if (!date.isBefore(cutoff)) {
      return true;
    }
  }
  return false;
}

String? _stateFor(_Person person) {
  final rows = <DbShooterRating>[
    if (person.lo != null) person.lo!,
    if (person.co != null) person.co!,
    if (person.loco != null) person.loco!,
  ]..sort((a, b) => b.lastSeen.compareTo(a.lastSeen));
  for (final rating in rows) {
    final state = _usState(rating);
    if (state != null) {
      return state;
    }
  }
  return null;
}

String? _usState(DbShooterRating rating) {
  final region = (rating.region ?? "").trim().toUpperCase().replaceAll(".", "");
  const allowed = {"", "US", "USA", "UNITED STATES", "UNITED STATES OF AMERICA"};
  if (!allowed.contains(region)) {
    return null;
  }
  final subdivision = rating.regionSubdivision;
  if (subdivision == null || subdivision.trim().isEmpty) {
    return null;
  }
  final code = normalizeUSState(subdivision);
  if (code != null) {
    return code;
  }
  final raw = subdivision.trim().toUpperCase().replaceAll(".", "");
  if (raw == "DC" || raw == "DISTRICT OF COLUMBIA" || raw == "WASHINGTON DC") {
    return "DC";
  }
  return null;
}

DbShooterRating _prefer(DbShooterRating? current, DbShooterRating next) {
  if (current == null) {
    return next;
  }
  if (next.lastSeen.isAfter(current.lastSeen)) {
    return next;
  }
  if (current.lastSeen.isAfter(next.lastSeen)) {
    return current;
  }
  if (next.cachedLength > current.cachedLength) {
    return next;
  }
  return current;
}

double _percentile(List<double> values, double p) {
  if (values.isEmpty) {
    return double.nan;
  }
  final sorted = [...values]..sort();
  if (sorted.length == 1) {
    return sorted.first;
  }
  final rank = p * (sorted.length - 1);
  final low = rank.floor();
  final high = rank.ceil();
  if (low == high) {
    return sorted[low];
  }
  final fraction = rank - low;
  return sorted[low] * (1 - fraction) + sorted[high] * fraction;
}

({double r, double p}) _spearman(List<double> xs, List<double> ys) {
  if (xs.length != ys.length || xs.length < 3) {
    return (r: double.nan, p: double.nan);
  }
  final r = _pearson(_ranks(xs), _ranks(ys));
  return (r: r, p: _normalTwoSidedP(r, xs.length));
}

double _pearson(List<double> xs, List<double> ys) {
  final n = xs.length;
  if (n != ys.length || n < 3) {
    return double.nan;
  }
  final meanX = xs.average;
  final meanY = ys.average;
  var numerator = 0.0;
  var sumX = 0.0;
  var sumY = 0.0;
  for (var i = 0; i < n; i++) {
    final dx = xs[i] - meanX;
    final dy = ys[i] - meanY;
    numerator += dx * dy;
    sumX += dx * dx;
    sumY += dy * dy;
  }
  if (sumX == 0 || sumY == 0) {
    return double.nan;
  }
  return numerator / sqrt(sumX * sumY);
}

List<double> _ranks(List<double> values) {
  final indexed = [for (var i = 0; i < values.length; i++) (i, values[i])];
  indexed.sort((a, b) => a.$2.compareTo(b.$2));
  final ranks = List<double>.filled(values.length, 0);
  var i = 0;
  while (i < indexed.length) {
    var j = i;
    while (j + 1 < indexed.length && indexed[j + 1].$2 == indexed[i].$2) {
      j++;
    }
    final averageRank = (i + 1 + j + 1) / 2.0;
    for (var k = i; k <= j; k++) {
      ranks[indexed[k].$1] = averageRank;
    }
    i = j + 1;
  }
  return ranks;
}

double _normalTwoSidedP(double r, int n) {
  if (r.isNaN || n < 3 || r.abs() >= 1) {
    if (r.abs() >= 1 && !r.isNaN) {
      return 0;
    }
    return double.nan;
  }
  final z = r.abs() * sqrt(n - 1);
  return (1 - _erf(z / sqrt(2))).clamp(0.0, 1.0);
}

double _erf(double x) {
  final sign = x < 0 ? -1.0 : 1.0;
  final a = x.abs();
  const p = 0.3275911;
  const a1 = 0.254829592;
  const a2 = -0.284496736;
  const a3 = 1.421413741;
  const a4 = -1.453152027;
  const a5 = 1.061405429;
  final t = 1.0 / (1.0 + p * a);
  final y = 1.0 - (((((a5 * t + a4) * t) + a3) * t + a2) * t + a1) * t * exp(-a * a);
  return sign * y;
}

String _gapColor(double gap, double maxAbs) {
  final t = (gap / maxAbs).clamp(-1.0, 1.0);
  const grayR = 228;
  const grayG = 228;
  const grayB = 228;
  if (t >= 0) {
    return _rgb(
      (grayR + (33 - grayR) * t).round(),
      (grayG + (102 - grayG) * t).round(),
      (grayB + (172 - grayB) * t).round(),
    );
  }
  final u = -t;
  return _rgb(
    (grayR + (180 - grayR) * u).round(),
    (grayG + (42 - grayG) * u).round(),
    (grayB + (42 - grayB) * u).round(),
  );
}

String _rgb(int r, int g, int b) {
  String channel(int value) => value.clamp(0, 255).toRadixString(16).padLeft(2, "0");
  return "#${channel(r)}${channel(g)}${channel(b)}";
}

String _fmt(double value) => value.isNaN ? "" : value.toStringAsFixed(1);
String _fmtSigned(double value) {
  if (value.isNaN) {
    return "";
  }
  final text = value.toStringAsFixed(1);
  if (value > 0) {
    return "+$text";
  }
  return text;
}

String _fmtCorr(({double r, double p}) corr) {
  if (corr.r.isNaN) {
    return "   n/a";
  }
  final p = corr.p.isNaN ? "n/a" : corr.p.toStringAsFixed(3);
  return "${corr.r.toStringAsFixed(3).padLeft(7)} (p≈$p)";
}

String _dollars(int value) {
  final digits = value.abs().toString();
  final buf = StringBuffer(value < 0 ? "-" : "");
  buf.write("\$");
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) {
      buf.write(",");
    }
    buf.write(digits[i]);
  }
  return buf.toString();
}

String _pct(double value) {
  if (value.isNaN) {
    return "";
  }
  return "${(value * 100).toStringAsFixed(0)}%";
}

String _xml(String text) {
  return text
      .replaceAll("&", "&amp;")
      .replaceAll("<", "&lt;")
      .replaceAll(">", "&gt;")
      .replaceAll('"', "&quot;");
}

Iterable<String> _numberKeys(DbShooterRating rating) sync* {
  final seen = <String>{};
  for (final raw in [
    rating.memberNumber,
    ...rating.knownMemberNumbers,
    ...rating.allPossibleMemberNumbers,
  ]) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed == "(invalid)") {
      continue;
    }
    final key = ShooterDeduplicator.normalizeNumberBasic(trimmed);
    if (key.isEmpty || !seen.add(key)) {
      continue;
    }
    yield key;
  }
}

class _PersonIdIndex {
  final Map<String, int> _keyToId = {};
  final Map<int, int> _redirect = {};
  var _nextId = 0;

  int _root(int id) {
    var current = id;
    while (_redirect.containsKey(current)) {
      current = _redirect[current]!;
    }
    return current;
  }

  int idFor(DbShooterRating rating) {
    final keys = _numberKeys(rating).toList();
    if (keys.isEmpty) {
      return _nextId++;
    }

    final found = <int>{};
    for (final key in keys) {
      final existing = _keyToId[key];
      if (existing != null) {
        found.add(_root(existing));
      }
    }

    late final int id;
    if (found.isEmpty) {
      id = _nextId++;
    }
    else {
      id = found.first;
      for (final other in found.skip(1)) {
        if (other != id) {
          _redirect[other] = id;
        }
      }
    }

    for (final key in keys) {
      _keyToId[key] = id;
    }
    return id;
  }

  int rootFor(DbShooterRating rating) => _root(idFor(rating));
}
