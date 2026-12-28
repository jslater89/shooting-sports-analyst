/*
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */

import 'package:collection/collection.dart';
import 'package:shooting_sports_analyst/data/database/schema/ratings/shooter_rating.dart';
import 'package:shooting_sports_analyst/data/ranking/deduplication/uspsa_deduplicator.dart';
import 'package:shooting_sports_analyst/data/sport/builtins/ipsc.dart';
import 'package:shooting_sports_analyst/data/sport/sport.dart';

/// Associate spellings the IPSC [checkUspsaAlternateForms] flag may expand.
/// Excludes noncanonical J numbers so a J entry does not search A/TY/FY.
final uspsaAssociateSpellingPattern = RegExp(r"^(A|TY|FY|F|TYF|FYF)\d+$");

bool isUspsaAssociateSpelling(String number) {
  return uspsaAssociateSpellingPattern.hasMatch(number);
}

/// Forms used when looking up and (on the link path) storing a member number
/// during rating ingest.
class MemberNumberFormSet {
  /// Probe order: the entered number first, then other alternate forms.
  final List<String> lookupKeys;

  /// When true, a single-hit join or create writes [lookupKeys] onto
  /// [DbShooterRating.allPossibleMemberNumbers]. When false, only spellings
  /// that actually appeared are recorded (the entered number).
  final bool storeAlternateForms;

  const MemberNumberFormSet({
    required this.lookupKeys,
    required this.storeAlternateForms,
  });

  /// Forms to write onto the rating when [storeAlternateForms] is true.
  List<String> get formsToStore => storeAlternateForms ? lookupKeys : const [];
}

/// Build the lookup/storage form set for a processed member number.
///
/// [usesSportLink] is true when the match is scored into the project through
/// an ingest sport link. [checkUspsaAlternateForms] is the IPSC project
/// setting; it is ignored unless [projectSport] is IPSC and the match is native.
MemberNumberFormSet memberNumberFormsForIngest({
  required String number,
  required Sport projectSport,
  required Sport matchSport,
  required bool usesSportLink,
  bool checkUspsaAlternateForms = false,
}) {
  final keys = <String>{};
  keys.add(number);

  final projectDeduplicator = projectSport.shooterDeduplicator;
  if(projectDeduplicator != null) {
    keys.addAll(projectDeduplicator.alternateForms(number));
  }

  var storeAlternateForms = projectDeduplicator != null;

  if(usesSportLink) {
    final matchDeduplicator = matchSport.shooterDeduplicator;
    if(matchDeduplicator != null) {
      keys.addAll(matchDeduplicator.alternateForms(number));
      storeAlternateForms = true;
    }
  }
  else if(
    checkUspsaAlternateForms
    && projectSport.name == ipscSportName
    && matchSport.name == ipscSportName
    && isUspsaAssociateSpelling(number)
  ) {
    keys.addAll(USPSADeduplicator().alternateForms(number));
    // Lookup expands; storage stays limited to spellings that appeared.
    storeAlternateForms = false;
  }

  // Entered number first, then the rest in stable insertion order without it.
  final lookupKeys = <String>[number];
  for(var key in keys) {
    if(key != number) {
      lookupKeys.add(key);
    }
  }

  return MemberNumberFormSet(
    lookupKeys: lookupKeys,
    storeAlternateForms: storeAlternateForms,
  );
}

/// Result of probing several member-number forms against existing ratings.
class MemberNumberProbeResult {
  /// The rating to join, if any. On a multi-hit this is the first distinct hit.
  final DbShooterRating? rating;

  /// Distinct ratings found, in probe order. Length greater than 1 is a
  /// data-consistency conflict.
  final List<DbShooterRating> distinctHits;

  const MemberNumberProbeResult({
    required this.rating,
    required this.distinctHits,
  });

  bool get isMultiHit => distinctHits.length > 1;
  bool get isEmpty => distinctHits.isEmpty;
}

/// Collapse probe hits that are the same rating, preserving first-seen order.
///
/// [hitsInProbeOrder] lists every non-null hit for each lookup key in order.
/// The first distinct rating wins. Equality is by object identity when either
/// rating is not yet persisted, otherwise by [DbShooterRating.id].
List<DbShooterRating> distinctRatingHits(List<DbShooterRating> hitsInProbeOrder) {
  final distinct = <DbShooterRating>[];
  for(var hit in hitsInProbeOrder) {
    final alreadySeen = distinct.any((existing) => _sameRating(existing, hit));
    if(!alreadySeen) {
      distinct.add(hit);
    }
  }
  return distinct;
}

MemberNumberProbeResult selectProbeResult(List<DbShooterRating> hitsInProbeOrder) {
  final distinct = distinctRatingHits(hitsInProbeOrder);
  return MemberNumberProbeResult(
    rating: distinct.firstOrNull,
    distinctHits: distinct,
  );
}

bool _sameRating(DbShooterRating a, DbShooterRating b) {
  if(identical(a, b)) {
    return true;
  }
  if(a.isPersisted && b.isPersisted) {
    return a.id == b.id;
  }
  return false;
}
