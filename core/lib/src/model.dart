import 'errors.dart';
import 'money.dart';

/// How an expense is shared out among its participants.
enum SplitMethod {
  /// The same amount each. Cents left over go 1 each to the 1st
  /// participants, in the order given.
  equal,

  /// Each participant's amount is given, and they must add up to the total.
  exact,

  /// Whole-number shares, such as 2 for an adult and 1 for a child.
  shares,

  /// Percentages in basis points (1% is 100), adding up to 10000.
  percent,
}

/// The most members a group may have, founders included. The server refuses a sync that would
/// add 1 more, and both apps refuse it in addMember before it is queued,
/// such that no offline change has to be dropped later for it.
const int maxMembers = 50;

/// The code points whose case [nameKey] ignores, as start and end pairs.
const List<int> _foldedRanges = [
  0x0000, 0x024F, 0x0370, 0x03FF, 0x0400, 0x0523, 0x0531, 0x0556, //
  0x1E00, 0x1EFF, 0x1F00, 0x1FFF, 0xFF21, 0xFF3A,
];

/// The form of a member name in which 2 names that differ only in case are
/// equal: Ana and ana, Émile and ÉMILE, Οδος and ΟΔΟΣ are each 1 name.
///
/// Case is ignored for the letters of Latin, Greek, Cyrillic, Armenian, in
/// the ranges of [_foldedRanges], 1 code point at a time, and final ς counts
/// as σ. İ (U+0130) and Ϳ (U+037F) keep the case they were typed in, and so
/// do the letters of every other script. The Dart VM and JavaScript lower-case
/// those differently: JavaScript makes İ i plus U+0307, where the Dart VM
/// makes it i. JavaScript lower-cases 465 letters that the Dart VM keeps, Ϳ
/// and the Cherokee and Georgian Mtavruli letters among them. JavaScript
/// makes Σ ς at the end of a word, where the Dart VM makes it σ. So the Dart
/// core and the TypeScript core told some names apart differently.
String nameKey(String name) {
  final out = StringBuffer();
  for (final rune in name.runes) {
    final char = String.fromCharCode(rune);
    if (rune == 0x0130 || rune == 0x037F || !_folds(rune)) {
      out.write(char);
    } else {
      final lower = char.toLowerCase();
      out.write(lower == '\u03C2' ? '\u03C3' : lower);
    }
  }
  return out.toString();
}

bool _folds(int rune) {
  for (var i = 0; i < _foldedRanges.length; i += 2) {
    if (rune >= _foldedRanges[i] && rune <= _foldedRanges[i + 1]) return true;
  }
  return false;
}

/// 1 person in a group. The id never changes. The name may.
class Member {
  const Member(this.id, this.name);

  final String id;
  final String name;

  Map<String, Object?> toJson() => {'id': id, 'name': name};

  factory Member.fromJson(Map<String, Object?> json) {
    final id = json['id'];
    final name = json['name'];
    if (id is! String || name is! String) {
      throw SplitError(
        'bad_member',
        'A member has an id and a name, both strings.',
      );
    }
    return Member(id, name);
  }

  @override
  bool operator ==(Object other) =>
      other is Member && other.id == id && other.name == name;

  @override
  int get hashCode => Object.hash(id, name);
}

/// An expense, or a transfer when [isTransfer] is true: [paidBy] paid
/// [amountCents], and [participants] each owe their part of it.
///
/// A transfer records 1 member paying another back. It has exactly 1
/// participant, the member who got the money, and its method is `exact`.
class Expense {
  Expense({
    required this.id,
    required this.description,
    required this.amountCents,
    required this.paidBy,
    required this.participants,
    this.method = SplitMethod.equal,
    this.weights = const [],
    this.isTransfer = false,
  });

  final String id;
  final String description;
  final int amountCents;
  final String paidBy;

  /// Member ids, in the order the split gives out left-over cents.
  final List<String> participants;
  final SplitMethod method;

  /// 1 number per participant: cents for `exact`, shares for `shares`,
  /// basis points for `percent`. Empty for `equal`.
  final List<int> weights;
  final bool isTransfer;

  Map<String, Object?> toJson() => {
    'id': id,
    'description': description,
    'amountCents': amountCents,
    'paidBy': paidBy,
    'participants': participants,
    'method': method.name,
    'weights': weights,
    'isTransfer': isTransfer,
  };

  factory Expense.fromJson(Map<String, Object?> json) {
    T field<T>(String name) {
      final value = json[name];
      if (value is! T) {
        throw SplitError(
          'bad_expense',
          'The expense field "$name" is missing or of the wrong type.',
        );
      }
      return value;
    }

    // An int as the TypeScript core reads it. With larger ints, the exact
    // parts [2^63 - 1, 2^63 - 1, 102] of 100 cents passed: their sum wraps
    // around 64 bits to 100.
    int safeInt(String name) {
      final value = json[name];
      if (!isSafeInt(value)) {
        throw SplitError(
          'bad_expense',
          'The expense field "$name" is missing or of the wrong type.',
        );
      }
      return value! as int;
    }

    final weights = json['weights'] ?? const <Object?>[];
    final isTransfer = json['isTransfer'] ?? false;
    if (weights is! List<Object?> || isTransfer is! bool) {
      throw SplitError(
        'bad_expense',
        'weights is a list and isTransfer is true or false, when given.',
      );
    }
    final methodName = json['method'] ?? 'equal';
    final method = SplitMethod.values.where((m) => m.name == methodName);
    if (method.isEmpty) {
      throw SplitError('bad_expense', 'Unknown split method "$methodName".');
    }
    return Expense(
      id: field<String>('id'),
      description: field<String>('description'),
      amountCents: safeInt('amountCents'),
      paidBy: field<String>('paidBy'),
      participants: field<List<Object?>>('participants').map((p) {
        if (p is! String) {
          throw SplitError('bad_expense', 'A participant must be a member id.');
        }
        return p;
      }).toList(),
      method: method.single,
      weights: weights.map((w) {
        if (!isSafeInt(w)) {
          throw SplitError('bad_expense', 'A weight must be a whole number.');
        }
        return w! as int;
      }).toList(),
      isTransfer: isTransfer,
    );
  }

  /// Checks the expense against the group's members. The split itself is
  /// checked by `splitExpense`.
  void validate(Set<String> memberIds) {
    if (id.isEmpty || id.length > 64) {
      throw SplitError('bad_expense', 'An expense id is 1 to 64 characters.');
    }
    if (description.trim().isEmpty || description.length > 200) {
      throw SplitError('bad_expense', 'A description is 1 to 200 characters.');
    }
    checkAmount(amountCents);
    if (!memberIds.contains(paidBy)) {
      throw SplitError(
        'unknown_member',
        'The payer "$paidBy" is not in the group.',
      );
    }
    if (participants.isEmpty) {
      throw SplitError(
        'bad_expense',
        'An expense needs at least 1 participant.',
      );
    }
    if (participants.toSet().length != participants.length) {
      throw SplitError('bad_expense', 'A participant is listed twice.');
    }
    for (final p in participants) {
      if (!memberIds.contains(p)) {
        throw SplitError(
          'unknown_member',
          'The participant "$p" is not in the group.',
        );
      }
    }
    if (isTransfer) {
      if (participants.length != 1 || participants.single == paidBy) {
        throw SplitError(
          'bad_transfer',
          'A transfer goes from 1 member to 1 other member.',
        );
      }
      if (method != SplitMethod.exact ||
          weights.length != 1 ||
          weights.single != amountCents) {
        throw SplitError(
          'bad_transfer',
          'A transfer has the method exact and 1 weight equal to its amount.',
        );
      }
    }
  }
}
