import 'package:characters/characters.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml_events.dart';

final _tokens = RegExp(r'\s+');

/// A container-internal location, never an executable or network URL.
class EpubTarget {
  const EpubTarget(this.document, [this.fragment = '']);
  final String document, fragment;
  static final _badPath = RegExp(r'[\\:\x00-\x1f\x7f]');
  static final _badFragment = RegExp(r'[\x00-\x1f\x7f]');
  static final _badEscape = RegExp(r'%(?![0-9a-fA-F]{2})');
  static EpubTarget? resolve(String base, String href) {
    if (href.isEmpty || href.length > 4096 || _badEscape.hasMatch(href)) {
      return null;
    }
    try {
      final uri = Uri.parse(href);
      if (uri.hasScheme || uri.hasAuthority || uri.hasQuery) return null;
      final decoded = Uri.decodeComponent(uri.path),
          fragment = Uri.decodeComponent(uri.fragment);
      if (_badPath.hasMatch(decoded) ||
          decoded.startsWith('/') ||
          fragment.length > 1024 ||
          _badFragment.hasMatch(fragment)) {
        return null;
      }
      final document = decoded.isEmpty
          ? base
          : p.posix.normalize(p.posix.join(p.posix.dirname(base), decoded));
      if (document.isEmpty ||
          document == '.' ||
          document == '..' ||
          document.startsWith('../') ||
          document.startsWith('/') ||
          _badPath.hasMatch(document) ||
          document.length > 4096) {
        return null;
      }
      return EpubTarget(document, fragment);
    } on FormatException {
      return null;
    }
  }

  List<Object> toRow() => [document, fragment];
}

class EpubAnchor {
  const EpubAnchor(this.target, this.offset);
  final EpubTarget target;
  final int offset;
  List<Object> toRow() => [...target.toRow(), offset];
  factory EpubAnchor.fromRow(List<dynamic> row) =>
      EpubAnchor(EpubTarget(row[0] as String, row[1] as String), row[2] as int);
}

class EpubLink {
  const EpubLink(
    this.start,
    this.end,
    this.target, {
    this.noteref = false,
    this.sourceDocument = '',
  });
  final int start, end;
  final EpubTarget target;
  final bool noteref;
  final String sourceDocument;
  List<Object> toRow() => [
    start,
    end,
    ...target.toRow(),
    noteref,
    sourceDocument,
  ];
  factory EpubLink.fromRow(List<dynamic> row) => EpubLink(
    row[0] as int,
    row[1] as int,
    EpubTarget(row[2] as String, row[3] as String),
    noteref: row[4] as bool,
    sourceDocument: row.length > 5 ? row[5] as String : '',
  );
}

class EpubNavEntry {
  const EpubNavEntry(
    this.ordinal,
    this.parent,
    this.depth,
    this.title,
    this.target,
  );
  final int ordinal, depth;
  final int? parent;
  final String title;
  final EpubTarget? target;
  List<Object?> toRow() => [
    ordinal,
    parent,
    depth,
    title,
    target?.document,
    target?.fragment,
  ];
  factory EpubNavEntry.fromRow(List<dynamic> row) => EpubNavEntry(
    row[0] as int,
    row[1] as int?,
    row[2] as int,
    row[3] as String,
    row[4] == null ? null : EpubTarget(row[4] as String, row[5] as String),
  );
}

/// Reader projection: targets stay in SQLite until an explicit link click.
class EpubLinkSpan {
  const EpubLinkSpan(
    this.id,
    this.start,
    this.end,
    this.documentId,
    this.noteref,
  );
  final int id, start, end, documentId;
  final bool noteref;
}

class EpubNavNode {
  const EpubNavNode(this.entry, this.offset, this.hasChildren);
  final EpubNavEntry entry;
  final int? offset;
  final bool hasChildren;
}

/// Bounded window index, including overlapping labels and zero-text images.
class EpubLinkIndex {
  EpubLinkIndex(Iterable<EpubLinkSpan> links) : _links = links.toList() {
    _links.sort((a, b) => a.start.compareTo(b.start));
    var end = -1;
    for (final link in _links) {
      if (link.end > end) end = link.end;
      _ends.add(end);
    }
  }
  final List<EpubLinkSpan> _links;
  final _ends = <int>[];
  Iterable<EpubLinkSpan> overlapping(int start, int end) sync* {
    var low = 0, high = _links.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (_ends[mid] < start) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    for (var i = low; i < _links.length && _links[i].start <= end; i++) {
      final l = _links[i];
      if (l.start == l.end
          ? l.start >= start && l.start <= end
          : l.end > start && l.start < end) {
        yield l;
      }
    }
  }
}

/// Adds metadata only. [offset] is supplied by the unchanged canonical text
/// normalizer, and its pending separator is never inserted into source twice.
class EpubLinkCollector {
  EpubLinkCollector(this.document, this.anchors, this.links);
  final String document;
  final List<EpubAnchor> anchors;
  final List<EpubLink> links;
  static final _badId = RegExp(r'[\x00-\x1f\x7f]');
  final _open =
      <({int start, int depth, EpubTarget target, bool note, bool image})>[];
  var _depth = 0;
  void add(
    XmlEvent event, {
    required int offset,
    required String text,
    required bool visible,
    required int pending,
    required int prefix,
  }) {
    if (event is XmlStartElementEvent) {
      final depth = _depth;
      if (!event.isSelfClosing) _depth++;
      if (!visible) return;
      final id = epubAttribute(event, 'id'),
          name = epubAttribute(event, 'name');
      final fragment = id?.isNotEmpty == true ? id : name;
      final start = offset + (text.isNotEmpty ? prefix : pending);
      if (fragment != null &&
          fragment.isNotEmpty &&
          fragment.length <= 1024 &&
          !_badId.hasMatch(fragment)) {
        anchors.add(EpubAnchor(EpubTarget(document, fragment), start));
      }
      if (event.localName.toLowerCase() == 'a' &&
          !event.isSelfClosing &&
          _open.length < 32) {
        final target = EpubTarget.resolve(
          document,
          epubAttribute(event, 'href') ?? '',
        );
        if (target != null) {
          final type = (epubAttribute(event, 'type') ?? '').split(_tokens),
              role = (epubAttribute(event, 'role') ?? '').split(_tokens);
          _open.add((
            start: start,
            depth: depth,
            target: target,
            note: type.contains('noteref') || role.contains('doc-noteref'),
            image: false,
          ));
        }
      }
      if (_open.isNotEmpty &&
          const {'img', 'image'}.contains(event.localName.toLowerCase())) {
        final link = _open.removeLast(),
            imageStart = offset + (text.isNotEmpty ? prefix : 0);
        _open.add((
          start: link.start < imageStart ? link.start : imageStart,
          depth: link.depth,
          target: link.target,
          note: link.note,
          image: true,
        ));
      }
    } else if (event is XmlEndElementEvent) {
      _depth--;
      if (_open.isNotEmpty && _open.last.depth == _depth) {
        final link = _open.removeLast();
        if (offset > link.start || link.image) {
          links.add(
            EpubLink(
              link.start,
              offset,
              link.target,
              noteref: link.note,
              sourceDocument: document,
            ),
          );
        }
      }
    }
  }
}

String? epubAttribute(XmlStartElementEvent event, String name) {
  for (final attribute in event.attributes) {
    if (attribute.localName == name) return attribute.value;
  }
  return null;
}

class _Label {
  static final _whitespace = RegExp(r'^\s+$', unicode: true);
  final _buffer = StringBuffer();
  var _units = 0, _space = false, _full = false;
  void add(String text) {
    if (_units >= 200 || _full) return;
    for (final character in text.characters) {
      if (_whitespace.hasMatch(character)) {
        if (_units > 0) _space = true;
        continue;
      }
      final extra = character.length + (_space ? 1 : 0);
      if (_units + extra > 200) {
        _full = true;
        return;
      }
      if (_space) _buffer.write(' ');
      _buffer.write(character);
      _units += extra;
      _space = false;
    }
  }

  String get value => _buffer.toString();
}

class _NavDraft {
  _NavDraft(this.ordinal, this.parent, this.xmlDepth);
  final int ordinal, xmlDepth;
  final int? parent;
  final group = _Label(), label = _Label();
  String? href;
  int? labelDepth;
  bool seenAnchor = false, hasChildren = false;
}

/// Bounded metadata only. The caller supplies the publication's guarded XML
/// stream; no XHTML body is flattened or modified by navigation extraction.
Future<List<EpubNavEntry>> parseEpubNavigation(
  Stream<XmlEvent> events,
  String document, {
  bool ncx = false,
}) async {
  final drafts = <_NavDraft>[], stack = <_NavDraft>[];
  int depth = 0;
  int? active;
  var completed = false;
  await for (final event in events) {
    if (event is XmlStartElementEvent) {
      final current = depth;
      if (!event.isSelfClosing) depth++;
      final tag = event.localName.toLowerCase();
      if (!completed &&
          active == null &&
          (ncx
              ? tag == 'navmap'
              : tag == 'nav' &&
                    ((epubAttribute(event, 'type') ?? '')
                            .split(_tokens)
                            .contains('toc') ||
                        (epubAttribute(event, 'role') ?? '')
                            .split(_tokens)
                            .contains('doc-toc')))) {
        if (!event.isSelfClosing) active = current;
      }
      if (active == null) continue;
      final isItem = ncx ? tag == 'navpoint' : tag == 'li';
      if (isItem) {
        if (drafts.length >= 20000 || stack.length >= 32) {
          throw const FormatException('EPUB 目录条目或层级过多');
        }
        if (stack.isNotEmpty) stack.last.hasChildren = true;
        final draft = _NavDraft(
          drafts.length,
          stack.lastOrNull?.ordinal,
          current,
        );
        drafts.add(draft);
        if (!event.isSelfClosing) stack.add(draft);
      } else if (stack.isNotEmpty) {
        final item = stack.last;
        if (ncx && tag == 'content' && item.href == null) {
          item.href = epubAttribute(event, 'src');
        }
        if ((ncx ? tag == 'navlabel' : tag == 'a') && !item.seenAnchor) {
          item.seenAnchor = true;
          if (!ncx) item.href = epubAttribute(event, 'href');
          if (!event.isSelfClosing) item.labelDepth = current;
        }
      }
    } else if (event is XmlEndElementEvent) {
      depth--;
      if (active == null) continue;
      if (stack.isNotEmpty) {
        final item = stack.last;
        if (item.labelDepth == depth) item.labelDepth = null;
        if (item.xmlDepth == depth) stack.removeLast();
      }
      if (active == depth) {
        active = null;
        completed = true;
      }
    } else if ((event is XmlTextEvent || event is XmlCDATAEvent) &&
        active != null &&
        stack.isNotEmpty) {
      final value = event is XmlTextEvent
          ? event.value
          : (event as XmlCDATAEvent).value;
      final item = stack.last;
      if (item.labelDepth != null) {
        item.label.add(value);
      } else if (!item.seenAnchor && !item.hasChildren && !ncx) {
        item.group.add(value);
      }
    }
  }
  final output = <EpubNavEntry>[], indices = <int, int>{};
  for (final item in drafts) {
    final label = item.label.value.isNotEmpty
        ? item.label.value
        : item.group.value;
    if (label.isEmpty && !item.hasChildren) continue;
    int? parent = item.parent;
    while (parent != null && !indices.containsKey(parent)) {
      parent = drafts[parent].parent;
    }
    final mapped = parent == null ? null : indices[parent];
    final ordinal = output.length;
    indices[item.ordinal] = ordinal;
    output.add(
      EpubNavEntry(
        ordinal,
        mapped,
        mapped == null ? 0 : output[mapped].depth + 1,
        label.isEmpty ? '目录分组' : label,
        item.href == null ? null : EpubTarget.resolve(document, item.href!),
      ),
    );
  }
  return output;
}
