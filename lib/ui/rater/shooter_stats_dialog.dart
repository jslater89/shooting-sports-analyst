/*
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */

import 'dart:math';

import 'package:collection/collection.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:shooting_sports_analyst/config/config.dart';
import 'package:shooting_sports_analyst/data/database/analyst_database.dart';
import 'package:shooting_sports_analyst/data/database/extensions/application_preferences.dart';
import 'package:shooting_sports_analyst/data/database/schema/preferences.dart';
import 'package:shooting_sports_analyst/data/ranking/interface/rating_data_source.dart';
import 'package:shooting_sports_analyst/data/ranking/model/career_stats.dart';
import 'package:shooting_sports_analyst/data/ranking/raters/glicko2/glicko2_rating.dart';
import 'package:shooting_sports_analyst/data/ranking/raters/latentlog/latent_log_rating.dart';
import 'package:shooting_sports_analyst/data/ranking/raters/openskill/openskill_rating.dart';
import 'package:shooting_sports_analyst/data/ranking/raters/points/points_rating.dart';
import 'package:shooting_sports_analyst/data/sport/builtins/registry.dart';
import 'package:shooting_sports_analyst/data/sport/model.dart';
import 'package:shooting_sports_analyst/data/sport/shooter/filter_set.dart';
import 'package:shooting_sports_analyst/logger.dart';
import 'package:shooting_sports_analyst/ui/colors.dart';
import 'package:shooting_sports_analyst/ui/rater/chart/rating_accumulator.dart';
import 'package:shooting_sports_analyst/ui/rater/rating_database_select_dialog.dart';
import 'package:shooting_sports_analyst/ui/rater/rating_select_dialog.dart';
import 'package:shooting_sports_analyst/ui/rater/shooter_comparison_dialog.dart';
import 'package:shooting_sports_analyst/ui/result_page.dart';
import 'package:shooting_sports_analyst/ui/widget/clickable_link.dart';
import 'package:shooting_sports_analyst/data/ranking/rater_types.dart';
import 'package:community_charts_flutter/community_charts_flutter.dart' as charts;
// ignore: implementation_imports
import 'package:community_charts_flutter/src/text_style.dart' as style;
// ignore: implementation_imports
import 'package:community_charts_flutter/src/text_element.dart' as element;
import 'package:shooting_sports_analyst/data/ranking/raters/elo/elo_shooter_rating.dart';
import 'package:shooting_sports_analyst/html_or/html_or.dart';
import 'package:shooting_sports_analyst/ui_util.dart';
import 'package:shooting_sports_analyst/util.dart';

final _log = SSALogger("ShooterStatsDialog");

final NumberFormat _separatedNumberFormat = NumberFormat("#,###");
final NumberFormat _nf = NumberFormat("####");
final NumberFormat _separatedDecimalFormat = NumberFormat("#,###.00");

/// This displays per-stage changes for a shooter.
class ShooterStatsDialog extends StatefulWidget {
  const ShooterStatsDialog({
    Key? key,
    required this.rating,
    this.match,
    this.sport,
    this.ratings,
    this.comparableRatings,
    this.showDivisions = false,
  }) : super(key: key);

  final bool showDivisions;
  final ShooterRating rating;
  final ShootingMatch? match;
  final RatingDataSource? ratings;
  final Iterable<ShooterRating>? comparableRatings;
  final Sport? sport;

  @override
  State<ShooterStatsDialog> createState() => _ShooterStatsDialogState();

  static Future<void> show(
    BuildContext context,
    ShooterRating rating,
    {
      ShootingMatch? match,
      Sport? sport,
      RatingDataSource? ratings,
      bool showDivisions = false,
      bool useRootNavigator = false,
      Iterable<ShooterRating>? comparableRatings,
    }
  ) async {
    return showDialog<void>(
      context: context,
      useRootNavigator: useRootNavigator,
      builder: (context) => ShooterStatsDialog(rating: rating, match: match, ratings: ratings, showDivisions: showDivisions, comparableRatings: comparableRatings),
    );
  }
}

class _ShooterStatsDialogState extends State<ShooterStatsDialog> {
  final ScrollController _rightController = ScrollController();
  final ScrollController _leftController = ScrollController();

  late ApplicationPreferences _appPrefs;
  /// Value last passed to [GlobalObjectKey] for the highlighted row.
  /// Event rows use the event's [hashCode]; match rows share one object per match,
  /// so every stage event of that match highlights the same row.
  Object? _highlightKey;
  /// Match source id to the [GlobalObjectKey] value for that match-history row.
  final Map<String, Object> _matchRowKeys = {};
  List<Widget>? _eventLines;
  List<Widget>? _historyLines;
  bool showingEvents = true;
  bool reverseHistoryLines = false;
  Sport get sport {
    if(widget.sport != null) {
      return widget.sport!;
    }
    if(widget.match != null) {
      return widget.match!.sport;
    }
    var lookup = SportRegistry().lookup(widget.rating.sportName);
    if(lookup != null) {
      return lookup;
    }
    throw StateError("unable to find sport for rating ${widget.rating.getName(suffixes: false)} ${widget.rating.memberNumber} ${widget.rating.sportName}");
  }
  late CareerStats careerStats;
  late PeriodicStats displayedStats;

  @override
  void initState() {
    super.initState();

    final sw = Stopwatch()..start();
    careerStats = CareerStats(sport, widget.rating);
    displayedStats = careerStats.careerStats;
    _appPrefs = AnalystDatabase().getPreferencesSync();
    showingEvents = _appPrefs.shooterStatsHistoryType == ShooterStatsHistoryType.events;
    reverseHistoryLines = _appPrefs.shooterStatsHistoryDescending;
    _log.v("initState CareerStats load: ${sw.elapsedMilliseconds}ms "
        "(${widget.rating.getName(suffixes: false)} ${widget.rating.memberNumber})");
  }

  String _divisionName(RatingEvent e) {
    return e.entry.division?.displayName ?? "UNK";
  }

  List<Widget> _buildEventLines() {
    final rating = widget.rating;
    _eventLines = displayedStats.events
      .map((e) {
        final infoLinesText = e.getInfoLinesText();
        return Tooltip(
        waitDuration: Duration(milliseconds: 500),
        message: infoLinesText,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ClickableLink(
                onTap: () {
                  _launchScoreView(e.entry.division, e.match, stage: e.stage);
                },
                child: _StatefulContainer(
                  key: GlobalObjectKey(e.hashCode),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      Expanded(
                        flex: 10,
                        child: Text("${e.eventName}${widget.showDivisions ? " (${_divisionName(e)})" : ""}",
                            style: Theme.of(context).textTheme.bodyMedium!.copyWith(color: e.ratingChange < 0 ? Theme.of(context).colorScheme.error : null)),
                      ),
                      Expanded(
                        flex: 2,
                        child: Align(
                            alignment: Alignment.centerRight,
                            child: Text("${rating.formatNumericRatingChange(e.ratingChange)}",
                                style:
                                Theme.of(context).textTheme.bodyMedium!.copyWith(color: e.ratingChange < 0 ? Theme.of(context).colorScheme.error : null))),
                      )
                    ],
                  ),
                ),
              ),
              Divider(
                height: 2,
                thickness: 1,
              )
            ],
          ),
        )
      );
    }).toList();
    return _eventLines!;
  }

  Future<void> exportCSV() async{
    String header = "Date,Match,StageNum,StageName,StageRounds,RatingBefore,RatingChange,RatingAfter\n";
    String content = "";

    for(var event in displayedStats.events) {
      content +=
          "${(event.match.date).toString()}"
          "${event.match.name}," +
          "${event.stage?.stageId ?? ""}," +
          "${event.stage?.name ?? ""}," +
          "${event.stage?.minRounds ?? ""}," +
          "${event.oldRating}," +
          "${event.ratingChange}," +
          "${event.newRating}\n";
    }

    var csv = header + content;

    await HtmlOr.saveFile("${widget.rating.getName(suffixes: false)}-rating-export.csv".safeFilename(replacement: "-"), csv);
  }

  List<Widget> _buildHistoryLines() {
    List<Widget> widgets = [];
    _matchRowKeys.clear();
    _highlightKey = null;

    // Only explain the parenthetical values if at least one row has them.
    final hasReferences = displayedStats.matchHistory.any((e) => e.hasReference);
    Widget header(String text, String referenceHint) {
      Widget label = Text(text, style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.end);
      if(hasReferences) {
        label = Tooltip(message: referenceHint, child: label);
      }
      return Expanded(flex: 1, child: label);
    }

    widgets.add(Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12.0),
      child: Row(
        children: [
          Expanded(flex: 4, child: Text("Match", style: Theme.of(context).textTheme.bodyMedium)),
          header("Place", "Place in your division. Where it differs, the place in the combined rating group is in parentheses."),
          header("Shooters", "Competitors in your division. Where it differs, the number in the combined rating group is in parentheses."),
          header("Percent", "Score in your division. Where it differs, the score in the combined rating group is in parentheses."),
          Expanded(flex: 1, child: Text("Rating change", style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.end))
        ],
      ),
    ));
    widgets.add(Divider(
      height: 2,
      thickness: 1,
    ));

    Iterable<MatchHistoryEntry> entries;
    if(reverseHistoryLines) {
      entries = displayedStats.matchHistory.reversed;
    }
    else {
      entries = displayedStats.matchHistory;
    }

    for(var entry in entries) {
      Text textWidget;
      var referencePercent = entry.hasReference ? (entry.referencePercentVictory ?? entry.referencePercentFinish) : null;
      var canonicalPercent = entry.percentVictory ?? entry.percentFinish;
      // Only show the reference when it differs from what's displayed for the canonical score.
      var referenceSuffix = referencePercent != null && referencePercent != canonicalPercent ? " ($referencePercent)" : "";
      if(entry.percentVictory != null) {
        textWidget = Text("${entry.percentVictory!}$referenceSuffix", style: Theme.of(context).textTheme.bodyMedium!.copyWith(fontWeight: FontWeight.bold), textAlign: TextAlign.end);
      }
      else {
        textWidget = Text("${entry.percentFinish}$referenceSuffix", style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.end);
      }
      var competitorsText = entry.referenceCompetitors != null && entry.referenceCompetitors != entry.competitors
          ? "${entry.competitors} (${entry.referenceCompetitors})"
          : "${entry.competitors}";
      var placeText = entry.hasReference && entry.referencePlace != entry.place
          ? "${entry.place.ordinalPlace} (${entry.referencePlace!.ordinalPlace})"
          : entry.place.ordinalPlace;
      String matchName = entry.match.name;
      if(entry.matchEntry.dq) {
        matchName += " (DQ)";
      }

      // already scaled
      entry.scaledRatingChange = entry.ratingChange;

      final rowKey = Object();
      _registerMatchRow(entry, rowKey);
      widgets.add(ClickableLink(
        onTap: () {
          _launchScoreView(entry.divisionEntered, entry.match);
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12.0),
          child: _StatefulContainer(
            key: GlobalObjectKey(rowKey),
            child: Row(
              children: [
                Expanded(flex: 4, child:
                  Tooltip(
                    child: Text(matchName, style: Theme.of(context).textTheme.bodyMedium),
                    message: programmerYmdFormat.format(entry.match.date),
                  )
                ),
                Expanded(flex: 1, child: Text(placeText, style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.end)),
                Expanded(flex: 1, child: Text(competitorsText, style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.end)),
                Expanded(flex: 1, child: textWidget),
                Expanded(flex: 1, child: Text("${widget.rating.formatNumericRatingChange(entry.scaledRatingChange ?? 0)}", style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.end))
              ],
            ),
          ),
        ),
      ));
      widgets.add(Divider(
        height: 2,
        thickness: 1,
      ));
    }

    _historyLines = widgets;
    return _historyLines!;
  }

  Future<ShooterRating?> _selectRating() async {
    ShooterRating? result;
    if(widget.comparableRatings != null && widget.comparableRatings!.isNotEmpty) {
      final rating2Result = await RatingListSelectDialog.show(
        context,
        ratings: widget.comparableRatings!.where((r) => r != widget.rating),
        multiple: false,
      );
      if(rating2Result != null && rating2Result.isNotEmpty) {
        result = rating2Result.first;
      }
    }
    else if(widget.ratings != null) {
      final rating2Result = await RatingDatabaseSelectDialog.show(
        context,
        dataSource: widget.ratings!,
        group: widget.rating.group,
        excludedRatings: [widget.rating],
        multiple: false,
        useAgedRatings: true,
        resortAgedRatings: true,
      );
      if(rating2Result != null && rating2Result.isNotEmpty) {
        result = rating2Result.first;
      }
    }
    else {
      _log.w("Shooter stats dialog has no rating source to select from");
    }
    return result;
  }

  @override
  Widget build(BuildContext context) {
    // if(rating.ratingEvents.length < 30) {
    //   events = rating.ratingEvents;
    // }
    // else {
    //   events = rating.ratingEvents.sublist(rating.ratingEvents.length - 30);
    // }
    final firstPaint = _eventLines == null || _historyLines == null;
    final buildSw = firstPaint ? (Stopwatch()..start()) : null;
    var eventLines = _eventLines ?? _buildEventLines();
    var historyLines = _historyLines ?? _buildHistoryLines();
    if(buildSw != null) {
      _log.v("first build history widgets: ${buildSw.elapsedMilliseconds}ms "
          "(events=${eventLines.length}, history=${historyLines.length})");
    }

    var uiScaleFactor = ChangeNotifierConfigLoader().uiConfig.uiScaleFactor;
    return AlertDialog(
      title: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              ClickableLink(
                url: Uri.parse("https://uspsa.org/classification/${widget.rating.memberNumber}"),
                child: Text("Ratings for ${widget.rating.getName(suffixes: false)} ${widget.rating.memberNumber} (${widget.rating.lastClassification?.displayName})"),
              ),
              Row(
                children: [
                  if(widget.rating.region != null) Text(widget.rating.region!, style: Theme.of(context).textTheme.titleSmall),
                  if(widget.rating.region != null && widget.rating.regionSubdivision != null) Text(" - ", style: Theme.of(context).textTheme.titleSmall),
                  if(widget.rating.regionSubdivision != null) Text(widget.rating.regionSubdivision!, style: Theme.of(context).textTheme.titleSmall),
                  if(widget.rating.region != null || widget.rating.regionSubdivision != null) SizedBox(width: 10),

                  Tooltip(
                    child: Icon(Icons.numbers),
                    message: "Known member numbers:\n${widget.rating.knownMemberNumbers.join("\n")}\n\n"
                      "All possible member numbers:\n${widget.rating.allPossibleMemberNumbers.join("\n")}",
                  ),
                  Tooltip(
                    message: "Compare this rating to another",
                    child: IconButton(
                      icon: Icon(Icons.compare_arrows),
                      onPressed: () async {
                        final rating2Result = await _selectRating();
                        if(rating2Result != null) {
                          RatingComparisonDialog.show(
                            context,
                            widget.rating,
                            rating2Result,
                            ratings: widget.ratings,
                            comparableRatings: widget.comparableRatings,
                          );
                        }
                      },
                    ),
                  ),
                  Tooltip(
                    message: "Export event-by-event ratings for this shooter",
                    child: IconButton(
                      icon: Icon(Icons.download),
                      onPressed: () {
                        exportCSV();
                      },
                    ),
                  ),
                  IconButton(
                    icon: Icon(Icons.close),
                    onPressed: Navigator.of(context).pop,
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
      content: Column(
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 8, bottom: 32),
            child: _buildChart(widget.rating),
          ),
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  flex: 3,
                  child: Scrollbar(
                    controller: _leftController,
                    child: SingleChildScrollView(
                      controller: _leftController,
                      child: Padding(
                        padding: EdgeInsets.only(right: 8.0 * uiScaleFactor),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.start,
                          // mainAxisSize: MainAxisSize.min,
                          children: [
                            SizedBox(height: 10),
                            DropdownMenu<int>(
                              initialSelection: 0,
                              label: Text("Period"),
                              dropdownMenuEntries: [
                                DropdownMenuEntry(value: 0, label: "Career"),
                                ...careerStats.years.map((e) => DropdownMenuEntry(value: e, label: e.toString())).toList(),
                              ],
                              onSelected: (value) {
                                if(value != null) {
                                  var stats = careerStats.statsForYear(value);
                                  if(stats != null) {
                                    setState(() {
                                      // rebuild chart and event table
                                      _eventLines = null;
                                      _historyLines = null;
                                      _highlightKey = null;
                                      _series = null;
                                      _chart = null;
                                      displayedStats = stats;
                                    });
                                  }
                                }
                              },
                            ),
                            ..._buildShooterStats(context),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                SizedBox(width: 10),
                Expanded(
                  flex: 5,
                  child: Column(
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ClickableLink(
                            child: Text(showingEvents ? "Event history" : "Match history",
                                style: Theme.of(context).textTheme.bodyMedium!.copyWith(color: Theme.of(context).colorScheme.tertiary)),
                            onTap: () {
                              setState(() {
                                showingEvents = !showingEvents;
                                _highlightKey = null;
                              });
                              _appPrefs.shooterStatsHistoryType = showingEvents ? ShooterStatsHistoryType.events : ShooterStatsHistoryType.matches;
                              AnalystDatabase().savePreferencesSync(_appPrefs);
                              _rightController.animateTo(0, duration: Duration(milliseconds: 200), curve: Curves.easeInOut);
                            },
                          ),
                          if(!showingEvents)
                            IconButton(
                              icon: Icon(reverseHistoryLines ? Icons.arrow_downward : Icons.arrow_upward),
                              onPressed: () {
                                setState(() {
                                  reverseHistoryLines = !reverseHistoryLines;
                                  _historyLines = null;
                              });
                              // History lines are ascending by default, so 'ascending' is 'not reversed'
                              _appPrefs.shooterStatsHistoryAscending = !reverseHistoryLines;
                              AnalystDatabase().savePreferencesSync(_appPrefs);
                            })
                        ],
                      ),
                      Expanded(
                        child: Scrollbar(
                          controller: _rightController,
                          thumbVisibility: true,
                          child: SingleChildScrollView(
                            controller: _rightController,
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if(showingEvents) ...eventLines,
                                if(!showingEvents) ...historyLines,
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  )
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // TODO: let raters build their own series, optionally?
  // Mostly for points rater, which doesn't do charts well
  // Doesn't do recreating well
  charts.Series<AccumulatedRatingEvent, int>? _series;
  charts.LineChart? _chart;
  late List<AccumulatedRatingEvent> _ratings;
  // TODO: go back to Division as key once rater is updated
  Map<String, charts.Color> _divisionColors = {};
  int _colorIndex = 0;

  List<charts.Color> _colorOptions = [
    charts.MaterialPalette.blue.shadeDefault,
    charts.MaterialPalette.indigo.shadeDefault,
    charts.MaterialPalette.teal.shadeDefault,
    charts.MaterialPalette.cyan.shadeDefault,
    charts.MaterialPalette.green.shadeDefault,
    charts.MaterialPalette.lime.shadeDefault,
    charts.MaterialPalette.yellow.shadeDefault,
    charts.MaterialPalette.deepOrange.shadeDefault,
    charts.MaterialPalette.red.shadeDefault,
    charts.MaterialPalette.purple.shadeDefault,
  ];

  Widget _buildChart(ShooterRating rating) {
    var size = MediaQuery.of(context).size;

    if(_series == null) {
      final chartSw = Stopwatch()..start();

      final accumulatedResult = accumulateRatingEvents(
        rating: rating,
        careerStats: careerStats,
        displayedStats: displayedStats,
      );

      _ratings = accumulatedResult.events;

      _series = charts.Series<AccumulatedRatingEvent, int>(
        id: 'Results',
        colorFn: (e, __) {
          if(!widget.showDivisions) return charts.MaterialPalette.blue.shadeDefault;

          var division = e.baseEvent.entry.division?.displayName;
          if(division == null) {
            return _colorOptions.first;
          }

          if(_divisionColors.containsKey(division)) {
            return _divisionColors[division]!;
          }
          else {
            var color = _colorOptions[_colorIndex];
            _colorIndex += 1;
            _colorIndex %= _colorOptions.length;
            _divisionColors[division] = color;
            return color;
          }
        },
        measureFn: (AccumulatedRatingEvent e, _) {
          return widget.rating.scaleRating(e.baseEvent.newRating);
        },
        domainFn: (_, int? index) => index!,
        measureLowerBoundFn: (e, i) {
          // TODO: "hasError" for algorithms?
          if(rating is EloShooterRating || rating is OpenskillRating || rating is Glicko2Rating || rating is LatentLogRating) {
            return widget.rating.scaleRating(e.baseEvent.newRating - e.errorAt);
          }
          return null;
        },
        measureUpperBoundFn: (e, i) {
          // TODO: "hasError" for algorithms?
          if(rating is EloShooterRating || rating is OpenskillRating || rating is Glicko2Rating || rating is LatentLogRating) {
            return widget.rating.scaleRating(e.baseEvent.newRating + e.errorAt);
          }
          return null;
        },
        data: _ratings,
      );

      double chartMinimum;
      double chartMaximum;

      double scaledMinWithError = widget.rating.scaleRating(accumulatedResult.minWithError);
      double scaledMaxWithError = widget.rating.scaleRating(accumulatedResult.maxWithError);

      if(accumulatedResult.maximumMinimum != null) {
        chartMinimum = min(accumulatedResult.maximumMinimum!, scaledMinWithError * 0.95);
      }
      else {
        chartMinimum = scaledMinWithError * 0.95;
      }

      if(accumulatedResult.minimumMaximum != null) {
        chartMaximum = max(accumulatedResult.minimumMaximum!, scaledMaxWithError * 1.05);
      }
      else {
        chartMaximum = scaledMaxWithError * 1.05;
      }

      List<charts.LineAnnotationSegment<Object>> yearAnnotations = [];
      for(var (i, year) in accumulatedResult.yearIndices.keys.indexed) {
        if(i == 0) {
          yearAnnotations.add(charts.LineAnnotationSegment<Object>(
            accumulatedResult.yearIndices[year]!,
            charts.RangeAnnotationAxisType.domain,
            startLabel: year.toString(),
            labelDirection: charts.AnnotationLabelDirection.vertical,
            labelPosition: charts.AnnotationLabelPosition.inside,
            labelStyleSpec: charts.TextStyleSpec(color: charts.Color.fromHex(code: ThemeColors.onBackgroundColorFaded(context).toHex())),
            color: charts.Color.fromHex(code: ThemeColors.onBackgroundColorFaded(context).toHex()),
            strokeWidthPx: 1,
          ));
        }
        else {
          yearAnnotations.add(charts.LineAnnotationSegment<Object>(
            accumulatedResult.yearIndices[year]! - 0.5,
            charts.RangeAnnotationAxisType.domain,
            startLabel: year.toString(),
            labelDirection: charts.AnnotationLabelDirection.vertical,
            labelPosition: charts.AnnotationLabelPosition.inside,
            labelStyleSpec: charts.TextStyleSpec(color: charts.Color.fromHex(code: ThemeColors.onBackgroundColorFaded(context).toHex())),
            color: charts.Color.fromHex(code: ThemeColors.onBackgroundColorFaded(context).toHex()),
            strokeWidthPx: 1,
          ));
        }
      }


      if(_chart == null) {
        _chart = charts.LineChart(
          [_series!],
          animate: false,
          behaviors: [
            charts.SelectNearest(
              eventTrigger: charts.SelectionTrigger.hover,
              selectionModelType: charts.SelectionModelType.info,
              maximumDomainDistancePx: 100,
            ),
            charts.SelectNearest(
              eventTrigger: charts.SelectionTrigger.tap,
              selectionModelType: charts.SelectionModelType.action,
              maximumDomainDistancePx: 100,
            ),
            charts.LinePointHighlighter(
              selectionModelType: charts.SelectionModelType.info,
              symbolRenderer: _EloTooltipRenderer(),
            ),
            charts.RangeAnnotation([
              ...yearAnnotations,
            ]),
          ],
          selectionModels: [
            charts.SelectionModelConfig(
              type: charts.SelectionModelType.info,
              updatedListener: (model) {
                if(model.hasDatumSelection) {
                  final picked = _ratings[model.selectedDatum[0].index!];
                  _EloTooltipRenderer.context = context;
                  _EloTooltipRenderer.index = model.selectedDatum[0].index!;
                  _EloTooltipRenderer.indexTotal = _ratings.length;
                  _EloTooltipRenderer.ratingFormatter = widget.rating.formatNumericRating;
                  _EloTooltipRenderer.ratingChangeFormatter = widget.rating.formatNumericRatingChange;
                  _EloTooltipRenderer.rating = picked.baseEvent.newRating;
                  _EloTooltipRenderer.error = picked.errorAt;
                  _highlight(picked);
                }
              },
            ),
            charts.SelectionModelConfig(
              type: charts.SelectionModelType.action,
              updatedListener: (model) {
                if(model.hasDatumSelection) {
                  final rating = _ratings[model.selectedDatum[0].index!];
                  _launchScoreView(rating.baseEvent.entry.division, rating.baseEvent.match, stage: rating.baseEvent.stage);
                }
              },
            )
          ],
          domainAxis: charts.NumericAxisSpec(
            renderSpec: charts.NoneRenderSpec(
                axisLineStyle: charts.LineStyleSpec(
                  color: charts.Color.fromHex(code: ThemeColors.onBackgroundColorFaded(context).toHex()),
                  thickness: 1,
                )
            ),
            showAxisLine: true,
          ),
          primaryMeasureAxis: charts.NumericAxisSpec(
            viewport: charts.NumericExtents(chartMinimum, chartMaximum),
            tickProviderSpec: charts.BasicNumericTickProviderSpec(
              dataIsInWholeNumbers: true,
              desiredMinTickCount: 8,
              desiredTickCount: 10,
            ),
            tickFormatterSpec: charts.BasicNumericTickFormatterSpec.fromNumberFormat(_nf),
            renderSpec: charts.GridlineRendererSpec(
              labelStyle: charts.TextStyleSpec(
                color: charts.Color.fromHex(code: ThemeColors.onBackgroundColorFaded(context).toHex()),
              ),
              axisLineStyle: charts.LineStyleSpec(
                color: charts.Color.fromHex(code: ThemeColors.onBackgroundColorFaded(context).toHex()),
                thickness: 1,
              ),
              lineStyle: charts.LineStyleSpec(
                color: charts.Color.fromHex(code: ThemeColors.onBackgroundColorFaded(context).toHex()),
                thickness: 1,
              ),
            ),
            showAxisLine: true,
          ),
        );
      }
      _log.v("first chart build: ${chartSw.elapsedMilliseconds}ms (${_ratings.length} points)");
    }

    double width = max(600, size.width * 0.9);
    double height = size.height > size.width ? width / 1.5 : width / 3;
    return SizedBox(
      height: height,
      width: width,
      child: _chart!,
    );
  }

  void _launchScoreView(Division? division, ShootingMatch match, {MatchStage? stage}) {
    var filters = FilterSet(match.sport, empty: true)
      ..mode = FilterMode.or;
    if(division != null) {
      filters.divisions = FilterSet.divisionListToMap(match.sport, [division]);
    }
    Navigator.of(context).push(MaterialPageRoute(builder: (context) {
      return ResultPage(
        canonicalMatch: match,
        initialStage: stage,
        initialFilters: filters,
        allowWhatIf: false,
        ratings: widget.ratings,
      );
    }));
  }

  void _registerMatchRow(MatchHistoryEntry entry, Object rowKey) {
    for(final id in entry.match.sourceIds) {
      _matchRowKeys[id] = rowKey;
    }
    _matchRowKeys[entry.event.wrappedEvent.matchId] = rowKey;
  }

  Object? _matchRowKeyFor(RatingEvent event) {
    final direct = _matchRowKeys[event.wrappedEvent.matchId];
    if(direct != null) {
      return direct;
    }
    for(final id in event.match.sourceIds) {
      final key = _matchRowKeys[id];
      if(key != null) {
        return key;
      }
    }
    return null;
  }

  void _highlight(AccumulatedRatingEvent e) {
    // Event history has one row per rating event. Match history has one row per
    // match, so stage events for that match all resolve to the same key.
    final Object? keyValue = showingEvents ? e.baseEvent.hashCode : _matchRowKeyFor(e.baseEvent);

    if(keyValue != null && keyValue == _highlightKey) {
      final ctx = GlobalObjectKey(keyValue).currentContext;
      if(ctx != null) {
        Scrollable.ensureVisible(ctx);
      }
      return;
    }

    if(_highlightKey != null) {
      final oldState = GlobalObjectKey(_highlightKey!).currentState;
      if(oldState is _StatefulContainerState) {
        oldState.highlighted = false;
      }
    }

    _highlightKey = keyValue;

    if(keyValue == null) {
      return;
    }

    final key = GlobalObjectKey(keyValue);
    final ctx = key.currentContext;
    if(ctx != null) {
      Scrollable.ensureVisible(ctx);
    }

    final state = key.currentState;
    if(state is _StatefulContainerState) {
      state.highlighted = true;
    }
  }

  bool get byStage {
    return careerStats.byStage;
  }


  List<Widget> _buildShooterStats(BuildContext context) {
    if(displayedStats.events.isEmpty) {
      return [Text("No data available", style: Theme.of(context).textTheme.bodyMedium)];
    }

    AverageRating average;
    bool byStage = displayedStats.byStage;
    int averageWindow = byStage ? 30 : 5;
    if(displayedStats.isCareer) {
      average = widget.rating.averageRating(
        window: averageWindow,
      );
    }
    else {
      average = widget.rating.averageRatingByDate(start: displayedStats.start, end: displayedStats.end);
    }
    var lifetimeAverage = widget.rating.averageRating(window: careerStats.careerStats.events.length);

    final rating = widget.rating;
    double currentRating = rating.rating;

    int powerFactorsPresent = 0;
    if(displayedStats.majorEntries > 0) powerFactorsPresent += 1;
    if(displayedStats.minorEntries > 0) powerFactorsPresent += 1;
    if(displayedStats.otherEntries > 0) powerFactorsPresent += 1;

    var levelI = displayedStats.matchesByLevel.keys.firstWhereOrNull((e) => e.eventLevel == EventLevel.local);
    var levelII = displayedStats.matchesByLevel.keys.firstWhereOrNull((e) => e.eventLevel == EventLevel.regional);
    var levelIIIPlus = displayedStats.matchesByLevel.keys.where((e) => e.eventLevel.index >= EventLevel.area.index);

    int levelICount = displayedStats.matchesByLevel[levelI] ?? 0;
    int levelIICount = displayedStats.matchesByLevel[levelII] ?? 0;
    int levelIIICount = 0;
    for(var level in levelIIIPlus) {
      levelIIICount += displayedStats.matchesByLevel[level] ?? 0;
    }

    bool hasClassMatchWins = displayedStats.classMatchPlaces.isNotEmpty || displayedStats.classMatchWins > 0;

    return [
      Row(
        children: [
          Expanded(flex: 4, child: Text("Current rating", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 2, child: Text(widget.rating.formatNumericRating(currentRating), style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      Divider(height: 2, thickness: 1),
      Row(
        children: [
          Expanded(flex: 4, child: Text("Peak rating", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 2, child: Text(widget.rating.formatNumericRating(lifetimeAverage.maxRating), style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      Divider(height: 2, thickness: 1),
      Row(
        children: [
          Expanded(flex: 4, child: Text("Average rating (${displayedStats.isCareer ? "past $averageWindow events" : displayedStats.start.year})", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 2, child: Text(widget.rating.formatNumericRating(average.averageOfIntermediates), style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      Divider(height: 2, thickness: 1),
      Row(
        children: [
          Expanded(flex: 2, child: Text("First/last seen", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 4, child: Text("${programmerYmdFormat.format(widget.rating.firstSeen)}/${programmerYmdFormat.format(widget.rating.lastSeen)}", style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      Divider(height: 2, thickness: 1),
      Row(
        children: [
          Expanded(flex: 4, child: Text("Min-max rating (${displayedStats.isCareer ? "past $averageWindow events" : displayedStats.start.year})", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 2, child: Text("${widget.rating.formatNumericRating(average.minRating)}-${widget.rating.formatNumericRating(average.maxRating)}", style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      Divider(height: 2, thickness: 1),
      if(displayedStats.isCareer) Row(
        children: [
          Expanded(flex: 4, child: Text("Min-max rating (all time)", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 2, child: Text("${widget.rating.formatNumericRating(widget.rating.careerMinimumRating)}-${widget.rating.formatNumericRating(widget.rating.careerMaximumRating)}", style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      if(displayedStats.isCareer) Divider(height: 2, thickness: 1),
      if(byStage) Row(
        children: [
          Expanded(flex: 4, child: Text("Total stages/matches", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 2, child: Text("${displayedStats.combinedEvents.length}/${displayedStats.matches.length}", style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      if(byStage) Divider(height: 2, thickness: 1),
      if(byStage && displayedStats.combinedEvents.length != displayedStats.events.length) Row(
        children: [
          Expanded(flex: 4, child: Text("Stages/matches with rating changes", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 2, child: Text("${displayedStats.events.length}/${displayedStats.matchesWithRatingChanges.length}", style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      if(byStage && displayedStats.combinedEvents.length != displayedStats.events.length) Divider(height: 2, thickness: 1),
      if(!byStage) Row(
        children: [
          Expanded(flex: 4, child: Text("Total matches", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 2, child: Text("${displayedStats.matches.length}", style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      if(!byStage) Divider(height: 2, thickness: 1),
      if(!byStage && displayedStats.combinedEvents.length != displayedStats.events.length) Row(
        children: [
          Expanded(flex: 4, child: Text("Matches with rating changes", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 2, child: Text("${displayedStats.matchesWithRatingChanges.length}", style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      if(!byStage && displayedStats.combinedEvents.length != displayedStats.events.length) Divider(height: 2, thickness: 1),
      Row(
        children: [
          Expanded(flex: 4, child: Text("Matches of level I/II/III", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 2, child: Text(
              "$levelICount/$levelIICount/$levelIIICount",
              style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      Divider(height: 2, thickness: 1),
      Row(
        children: [
          Expanded(flex: 4, child: Text("Match wins/class wins", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 2, child: Text(
              "${displayedStats.matchWins}/${hasClassMatchWins ? displayedStats.classMatchWins : "-"}",
              style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      Divider(height: 2, thickness: 1),
      Row(
        children: [
          Expanded(flex: 4, child: Text("Avg. match place/class place", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 2, child: Text(
              "${displayedStats.matchPlaces.isNotEmpty ? displayedStats.matchPlaces.average.toStringAsFixed(1) : "-"}/"
              "${displayedStats.classMatchPlaces.isNotEmpty ? displayedStats.classMatchPlaces.average.toStringAsFixed(1) : "-"}",
              style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      Divider(height: 2, thickness: 1),
      Row(
        children: [
          Expanded(flex: 4, child: Text("Avg. match pct./class pct.", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 2, child: Text(
              "${displayedStats.matchPercentages.isNotEmpty ? displayedStats.matchPercentages.average.toStringAsFixed(1) : "-"}/"
              "${displayedStats.classMatchPercentages.isNotEmpty ? displayedStats.classMatchPercentages.average.toStringAsFixed(1) : "-"}",
              style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      Divider(height: 2, thickness: 1),
      Row(
        children: [
          Expanded(flex: 4, child: Text("Avg. no. competitors", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 2, child: Text(
              "${displayedStats.competitorCounts.isNotEmpty ? displayedStats.competitorCounts.average.toStringAsFixed(1) : "-"}",
              style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      Divider(height: 2, thickness: 1),
      if(byStage) Row(
        children: [
          Expanded(flex: 4, child: Text("Stage wins/class stage wins", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 2, child: Text(
              "${displayedStats.stageWins}/${displayedStats.classStageWins}",
              style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      if(byStage) Divider(height: 2, thickness: 1),
      if(byStage) Row(
        children: [
          Expanded(flex: 4, child: Text("Avg. stage pct./class stage pct.", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 2, child: Text(
              "${displayedStats.stagePercentages.isNotEmpty ? displayedStats.stagePercentages.average.toStringAsFixed(1) : "-"}/"
              "${displayedStats.classStagePercentages.isNotEmpty ? displayedStats.classStagePercentages.average.toStringAsFixed(1) : "-"}",
              style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      if(byStage) Divider(height: 2, thickness: 1),
      if(byStage) Row(
        children: [
          Expanded(flex: 4, child: Text("Avg. stage finish/class stage finish", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 2, child: Text(
              "${displayedStats.stageFinishes.isNotEmpty ? displayedStats.stageFinishes.average.toStringAsFixed(1) : "-"}/"
              "${displayedStats.classStageFinishes.isNotEmpty ? displayedStats.classStageFinishes.average.toStringAsFixed(1) : "-"}",
              style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      if(byStage) Divider(height: 2, thickness: 1),
      if(powerFactorsPresent > 1) Row(
        children: [
          Expanded(flex: 4, child: Text("Major/minor/other PF", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 2, child: Text(
              "${(displayedStats.majorEntries / displayedStats.totalEntries).asPercentage(decimals: 0)}%/${(displayedStats.minorEntries / displayedStats.totalEntries).asPercentage(decimals: 0)}%/${(displayedStats.otherEntries / displayedStats.totalEntries).asPercentage(decimals: 0)}%"
              , style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      if(powerFactorsPresent > 1) Divider(height: 2, thickness: 1),
      Row(
        children: [
          Expanded(flex: 4, child: Text("Total hits", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 4, child: Text(displayedStats.totalScore?.scoringEventText(sport) ?? "",
              style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      Divider(height: 2, thickness: 1),
      Row(
        children: [
          Expanded(flex: 2, child: Text("Hit percentages", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 4, child: Text(displayedStats.totalScore?.hitPercentagesText(sport) ?? "",
              style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      Divider(height: 2, thickness: 1),
      Row(
        children: [
          Expanded(flex: 4, child: Text("Total time/points/hit factor", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 4, child: Text(
            // TODO: display hit factor, final time, or points based on scoring
              "${_separatedDecimalFormat.format(displayedStats.totalScore!.finalTime)} s/${_separatedNumberFormat.format(displayedStats.totalPoints)} pts/${(displayedStats.totalPoints / displayedStats.totalScore!.finalTime).toStringAsFixed(4)} HF",
              style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      Divider(height: 2, thickness: 1),
      Row(
        children: [
          Expanded(flex: 4, child: Text("DQs", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 4, child: Text(
              "${displayedStats.dqs.length}",
              style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      Divider(height: 2, thickness: 1),
      if(widget.rating is PointsRating) Row(
        children: [
          Expanded(flex: 4, child: Text("Points from scores", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 4, child: Text(
              "${(widget.rating as PointsRating).ratingFromScores.toStringAsFixed(1)}",
              style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      if(widget.rating is PointsRating) Divider(height: 2, thickness: 1),
      if(widget.rating is PointsRating) Row(
        children: [
          Expanded(flex: 4, child: Text("Points from participation", style: Theme.of(context).textTheme.bodyMedium)),
          Expanded(flex: 4, child: Text(
              "${(widget.rating as PointsRating).ratingFromParticipation.toStringAsFixed(1)}",
              style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.right)),
        ],
      ),
      if(widget.rating is PointsRating) Divider(height: 2, thickness: 1),
    ];
  }
}

class _EloTooltipRenderer extends charts.CircleSymbolRenderer {
  static late BuildContext context;
  static late double rating;
  static late double error;
  static late int index;
  static late int indexTotal;
  static late String Function(double) ratingFormatter;
  static late String Function(double) ratingChangeFormatter;

  @override
  void paint(charts.ChartCanvas canvas, Rectangle<num> bounds, {List<int>? dashPattern, charts.Color? fillColor, charts.FillPatternType? fillPattern, charts.Color? strokeColor, double? strokeWidthPx}) {
    super.paint(canvas, bounds, dashPattern: dashPattern, fillColor: fillColor, strokeColor: strokeColor, strokeWidthPx: strokeWidthPx);

    var proportion = index.toDouble() / (indexTotal.toDouble() - 1);
    var leftOffset = -(proportion * 60) + 10;

    if(leftOffset.isNaN) {
      return;
    }

    if(rating.isNaN || rating.isInfinite) {
      return;
    }

    var ratingText = ratingFormatter(rating);
    if(error != 0 && !error.isNaN && !error.isInfinite) {
      ratingText += "±${ratingChangeFormatter(error)}";
    }

    canvas.drawRect(
        Rectangle(bounds.left - 5, bounds.top - 30, bounds.width + 10, bounds.height + 10),
        fill: charts.Color.transparent
    );
    var textStyle = style.TextStyle();
    var color = ThemeColors.onBackgroundColor(context);
    textStyle.color = charts.Color.fromHex(code: color.toHex());
    textStyle.fontSize = 12;
    canvas.drawText(
        element.TextElement("$ratingText", style: textStyle),
        (bounds.left + leftOffset).round(),
        (bounds.top - 40).round()
    );
  }
}

class _StatefulContainer extends StatefulWidget {
  const _StatefulContainer({Key? key, required this.child}) : super(key: key);

  final Widget child;

  @override
  State<_StatefulContainer> createState() => _StatefulContainerState();
}

class _StatefulContainerState extends State<_StatefulContainer> {
  bool _highlighted = false;

  bool get highlighted => _highlighted;
  set highlighted(bool value) {
    setState(() {
      _highlighted = value;
    });
  }

  @override
  Widget build(BuildContext context) {
    var bgColor = ThemeColors.onBackgroundColor(context);
    return Container(
      color: highlighted ? bgColor.withValues(alpha: 0.1) : null,
      child: widget.child,
    );
  }
}
