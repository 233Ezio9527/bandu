import 'package:flutter/services.dart' show rootBundle;

Future<String> loadRelationshipSkill() =>
    rootBundle.loadString('assets/skills/reading-relationships.md');
