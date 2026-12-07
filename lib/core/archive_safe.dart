import 'package:path/path.dart' as p;

String archiveTarget(String root, String name) {
  final base = p.normalize(p.absolute(root));
  final target = p.normalize(p.join(base, name));
  if (target != base && !p.isWithin(base, target)) {
    throw StateError('unsafe path in archive: $name');
  }
  return target;
}
