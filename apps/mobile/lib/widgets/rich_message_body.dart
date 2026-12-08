import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/app_theme.dart';

/// Alignment parsed from a GFM Markdown table separator row (`:---`, `:---:`, `---:`).
enum _TableAlign { left, center, right }

sealed class _MdBlock {
  const _MdBlock();
}

class _MdParagraphBlock extends _MdBlock {
  const _MdParagraphBlock(this.text);
  final String text;
}

class _MdHeadingBlock extends _MdBlock {
  const _MdHeadingBlock(this.level, this.text);
  final int level;
  final String text;
}

class _MdRuleBlock extends _MdBlock {
  const _MdRuleBlock();
}

class _MdCodeBlock extends _MdBlock {
  const _MdCodeBlock(this.code, {this.language = ''});
  final String code;
  final String language;
}

class _MdTableBlock extends _MdBlock {
  const _MdTableBlock({
    required this.headers,
    required this.alignments,
    required this.rows,
  });
  final List<String> headers;
  final List<_TableAlign> alignments;
  final List<List<String>> rows;
}

final RegExp _kTableSepCellRe = RegExp(r'^:?-{2,}:?$');
final RegExp _kHeadingRe = RegExp(r'^(#{1,4})\s+(.+)$');
final RegExp _kRuleRe = RegExp(r'^\s*(?:[-*_]\s*){3,}$');
final RegExp _kFenceOpenRe = RegExp(r'^```([^\s`]*)\s*$');
final RegExp _kInlineTokenRe = RegExp(
  r'(`[^`\n]+`|\*\*[^*\n]+?\*\*|~~[^~\n]+?~~|\[([^\]\n]+)\]\((https?://[^\s)]+)\)|(https?://[^\s<>()\[\]{}]+)|@[A-Za-z0-9가-힣._-]+)',
);

/// Splits a Markdown pipe-table row into trimmed cell strings.
List<String>? _parsePipeCells(String rawLine) {
  final trimmed = rawLine.trim();
  if (!trimmed.contains('|')) return null;
  var inner = trimmed;
  if (inner.startsWith('|')) inner = inner.substring(1);
  if (inner.endsWith('|') && !inner.endsWith(r'\|')) {
    inner = inner.substring(0, inner.length - 1);
  }
  final cells = <String>[];
  final buf = StringBuffer();
  for (var i = 0; i < inner.length; i++) {
    final ch = inner[i];
    if (ch == r'\' && i + 1 < inner.length && inner[i + 1] == '|') {
      buf.write('|');
      i++;
      continue;
    }
    if (ch == '|') {
      cells.add(buf.toString().trim());
      buf.clear();
      continue;
    }
    buf.write(ch);
  }
  cells.add(buf.toString().trim());
  if (cells.length < 2) return null;
  return cells;
}

/// Parses a GFM table separator line (`|---|---:|`) and returns column alignments.
List<_TableAlign>? _parseTableSeparator(String rawLine) {
  final cells = _parsePipeCells(rawLine);
  if (cells == null || cells.length < 2) return null;
  final aligns = <_TableAlign>[];
  for (final cell in cells) {
    final c = cell.replaceAll(' ', '');
    if (!_kTableSepCellRe.hasMatch(c)) return null;
    if (c.startsWith(':') && c.endsWith(':')) {
      aligns.add(_TableAlign.center);
    } else if (c.endsWith(':')) {
      aligns.add(_TableAlign.right);
    } else {
      aligns.add(_TableAlign.left);
    }
  }
  return aligns;
}

/// Returns true if [text] contains a GFM Markdown table.
bool containsMarkdownTable(String text) {
  final lines = text.split('\n');
  for (var i = 0; i + 1 < lines.length; i++) {
    final headers = _parsePipeCells(lines[i]);
    if (headers == null) continue;
    final sep = _parseTableSeparator(lines[i + 1]);
    if (sep != null && sep.length >= 2) return true;
  }
  return false;
}

/// Builds a preview for long messages without slicing Markdown tables mid-row.
String buildSmartMessagePreview(
  String text, {
  int maxLines = 10,
  int maxChars = 420,
}) {
  final trimmed = text.trim();
  final lines = trimmed.split('\n');

  // If the preview includes a Markdown table, keep complete rows (header + sep + up to 4 data rows)
  // so the collapsed chat bubble renders a clean miniature table instead of broken pipes.
  if (containsMarkdownTable(trimmed)) {
    final out = <String>[];
    var i = 0;
    var tableRowsKept = 0;
    var truncated = false;
    while (i < lines.length && out.length < maxLines + 2) {
      if (i + 1 < lines.length &&
          _parsePipeCells(lines[i]) != null &&
          _parseTableSeparator(lines[i + 1]) != null) {
        out.add(lines[i]);
        out.add(lines[i + 1]);
        i += 2;
        while (i < lines.length && _parsePipeCells(lines[i]) != null) {
          if (tableRowsKept < 4) {
            out.add(lines[i]);
            tableRowsKept++;
            i++;
          } else {
            truncated = true;
            break;
          }
        }
        if (truncated) break;
        continue;
      }
      out.add(lines[i]);
      i++;
    }
    if (i < lines.length) truncated = true;
    final joined = out.join('\n').trimRight();
    if (!truncated) return joined;
    // Append ellipsis on its own line if ending in a table row so the last row parses cleanly.
    if (out.isNotEmpty && _parsePipeCells(out.last) != null) {
      return '$joined\n…';
    }
    return joined.endsWith('…') ? joined : '$joined…';
  }

  var clipped = lines.length > maxLines
      ? lines.take(maxLines).join('\n')
      : trimmed;
  final runes = clipped.runes.toList();
  if (runes.length > maxChars) {
    clipped = String.fromCharCodes(runes.take(maxChars)).trimRight();
  }
  clipped = clipped.trimRight();
  if (clipped.endsWith('…') || clipped.endsWith('...')) return clipped;
  return '$clipped…';
}

List<_MdBlock> _parseMarkdownBlocks(String text) {
  final lines = text
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .split('\n');
  final blocks = <_MdBlock>[];
  final paraBuf = <String>[];

  void flushParagraph() {
    while (paraBuf.isNotEmpty && paraBuf.first.trim().isEmpty) {
      paraBuf.removeAt(0);
    }
    while (paraBuf.isNotEmpty && paraBuf.last.trim().isEmpty) {
      paraBuf.removeLast();
    }
    if (paraBuf.isNotEmpty) {
      blocks.add(_MdParagraphBlock(paraBuf.join('\n')));
      paraBuf.clear();
    }
  }

  var i = 0;
  while (i < lines.length) {
    final line = lines[i];

    // 1) Fenced code block
    final fenceMatch = _kFenceOpenRe.firstMatch(line.trim());
    if (fenceMatch != null) {
      flushParagraph();
      final lang = (fenceMatch.group(1) ?? '').trim();
      final codeLines = <String>[];
      i++;
      while (i < lines.length && !lines[i].trim().startsWith('```')) {
        codeLines.add(lines[i]);
        i++;
      }
      if (i < lines.length) i++; // consume closing ```
      blocks.add(_MdCodeBlock(codeLines.join('\n'), language: lang));
      continue;
    }

    // 2) GFM Pipe Table (header + separator + 0..N rows)
    if (i + 1 < lines.length) {
      final headerCells = _parsePipeCells(line);
      final sepAligns = headerCells != null
          ? _parseTableSeparator(lines[i + 1])
          : null;
      if (headerCells != null && sepAligns != null) {
        flushParagraph();
        final colCount = headerCells.length > sepAligns.length
            ? headerCells.length
            : sepAligns.length;
        final paddedHeaders = List<String>.generate(
          colCount,
          (idx) => idx < headerCells.length ? headerCells[idx] : '',
        );
        final paddedAligns = List<_TableAlign>.generate(
          colCount,
          (idx) => idx < sepAligns.length ? sepAligns[idx] : _TableAlign.left,
        );
        final rows = <List<String>>[];
        i += 2;
        while (i < lines.length) {
          final rowLine = lines[i];
          if (rowLine.trim().isEmpty) break;
          final cells = _parsePipeCells(rowLine);
          if (cells == null) break;
          rows.add(
            List<String>.generate(
              colCount,
              (idx) => idx < cells.length ? cells[idx] : '',
            ),
          );
          i++;
        }
        blocks.add(
          _MdTableBlock(
            headers: paddedHeaders,
            alignments: paddedAligns,
            rows: rows,
          ),
        );
        continue;
      }
    }

    // 3) Heading (`# ...` .. `#### ...`)
    final headMatch = _kHeadingRe.firstMatch(line.trim());
    if (headMatch != null) {
      flushParagraph();
      blocks.add(
        _MdHeadingBlock(headMatch.group(1)!.length, headMatch.group(2)!.trim()),
      );
      i++;
      continue;
    }

    // 4) Horizontal rule (`---`, `***`)
    if (_kRuleRe.hasMatch(line)) {
      flushParagraph();
      blocks.add(const _MdRuleBlock());
      i++;
      continue;
    }

    paraBuf.add(line);
    i++;
  }
  flushParagraph();
  return blocks;
}

/// Builds rich inline spans supporting `**bold**`, `` `code` ``, `~~strike~~`,
/// `[label](https://...)`, and `@mentions`.
List<InlineSpan> buildRichMarkdownInlineSpans(
  String text,
  TextStyle baseStyle, {
  required bool isDark,
  required bool isMine,
  void Function(String url)? onOpenUrl,
  void Function(String url, String? label)? onOpenLink,
}) {
  final matches = _kInlineTokenRe.allMatches(text);
  if (matches.isEmpty) {
    return [TextSpan(text: text, style: baseStyle)];
  }
  final mentionColor = isMine
      ? const Color(0xFF0A4F48)
      : (isDark ? AppColors.teal : AppColors.lightTeal);
  final codeBg = isMine
      ? Colors.black.withValues(alpha: 0.08)
      : (isDark
            ? Colors.white.withValues(alpha: 0.10)
            : Colors.black.withValues(alpha: 0.06));
  final linkColor = isMine
      ? const Color(0xFF0A4F48)
      : (isDark ? AppColors.teal : AppColors.lightTeal);

  final spans = <InlineSpan>[];
  void openLink(String url, String? label) {
    if (onOpenLink != null) {
      onOpenLink(url, label);
    } else {
      onOpenUrl?.call(url);
    }
  }

  TapGestureRecognizer? linkRecognizer(String url, String? label) {
    if (onOpenUrl == null && onOpenLink == null) return null;
    return TapGestureRecognizer()..onTap = () => openLink(url, label);
  }

  var cursor = 0;
  for (final m in matches) {
    if (m.start > cursor) {
      spans.add(
        TextSpan(text: text.substring(cursor, m.start), style: baseStyle),
      );
    }
    final tok = m.group(0)!;
    if (tok.startsWith('`') && tok.endsWith('`') && tok.length >= 2) {
      spans.add(
        TextSpan(
          text: tok.substring(1, tok.length - 1),
          style: baseStyle.copyWith(
            fontFamily: 'monospace',
            fontSize: (baseStyle.fontSize ?? 13.5) - 0.8,
            backgroundColor: codeBg,
          ),
        ),
      );
    } else if (tok.startsWith('**') && tok.endsWith('**') && tok.length >= 4) {
      spans.add(
        TextSpan(
          text: tok.substring(2, tok.length - 2),
          style: baseStyle.copyWith(fontWeight: FontWeight.w700),
        ),
      );
    } else if (tok.startsWith('~~') && tok.endsWith('~~') && tok.length >= 4) {
      spans.add(
        TextSpan(
          text: tok.substring(2, tok.length - 2),
          style: baseStyle.copyWith(decoration: TextDecoration.lineThrough),
        ),
      );
    } else if (tok.startsWith('[') &&
        m.group(2) != null &&
        m.group(3) != null) {
      final label = m.group(2)!;
      final url = m.group(3)!;
      spans.add(
        TextSpan(
          text: label,
          style: baseStyle.copyWith(
            color: linkColor,
            decoration: TextDecoration.underline,
            fontWeight: FontWeight.w600,
          ),
          recognizer: linkRecognizer(url, label),
        ),
      );
    } else if (m.group(4) != null) {
      final rawUrl = m.group(4)!;
      final cleanUrl = rawUrl.replaceFirst(
        RegExp(r'[.,!?;:…\u0027\u0022]+$'),
        '',
      );
      final trailing = rawUrl.substring(cleanUrl.length);
      spans.add(
        TextSpan(
          text: cleanUrl,
          style: baseStyle.copyWith(
            color: linkColor,
            decoration: TextDecoration.underline,
            fontWeight: FontWeight.w600,
          ),
          recognizer: linkRecognizer(cleanUrl, null),
        ),
      );
      if (trailing.isNotEmpty) {
        spans.add(TextSpan(text: trailing, style: baseStyle));
      }
    } else if (tok.startsWith('@')) {
      spans.add(
        TextSpan(
          text: tok,
          style: baseStyle.copyWith(
            color: mentionColor,
            fontWeight: FontWeight.w700,
          ),
        ),
      );
    } else {
      spans.add(TextSpan(text: tok, style: baseStyle));
    }
    cursor = m.end;
  }
  if (cursor < text.length) {
    spans.add(TextSpan(text: text.substring(cursor), style: baseStyle));
  }
  return spans;
}

/// Renders chat message text with GFM pipe tables (horizontally scrollable),
/// fenced code blocks, headings, bold/code/links, and `@mentions`.
class RichMessageBody extends StatelessWidget {
  const RichMessageBody({
    super.key,
    required this.text,
    required this.baseStyle,
    required this.isDark,
    required this.isMine,
    this.maxLines,
    this.onOpenUrl,
    this.onOpenLink,
  });

  final String text;
  final TextStyle baseStyle;
  final bool isDark;
  final bool isMine;
  final int? maxLines;
  final void Function(String url)? onOpenUrl;
  final void Function(String url, String? label)? onOpenLink;

  @override
  Widget build(BuildContext context) {
    final blocks = _parseMarkdownBlocks(text);
    if (blocks.isEmpty) {
      return const SizedBox.shrink();
    }
    // Fast path for a single plain paragraph (preserves compact Text.rich layout & maxLines).
    if (blocks.length == 1 && blocks.first is _MdParagraphBlock) {
      return Text.rich(
        TextSpan(
          children: buildRichMarkdownInlineSpans(
            (blocks.first as _MdParagraphBlock).text,
            baseStyle,
            isDark: isDark,
            isMine: isMine,
            onOpenUrl: onOpenUrl,
            onOpenLink: onOpenLink,
          ),
        ),
        maxLines: maxLines,
        overflow: maxLines != null ? TextOverflow.ellipsis : TextOverflow.clip,
      );
    }

    final children = <Widget>[];
    for (var i = 0; i < blocks.length; i++) {
      if (i > 0) {
        children.add(const SizedBox(height: 8));
      }
      final b = blocks[i];
      switch (b) {
        case _MdParagraphBlock(:final text):
          children.add(
            Text.rich(
              TextSpan(
                children: buildRichMarkdownInlineSpans(
                  text,
                  baseStyle,
                  isDark: isDark,
                  isMine: isMine,
                  onOpenUrl: onOpenUrl,
                  onOpenLink: onOpenLink,
                ),
              ),
            ),
          );
        case _MdHeadingBlock(:final level, :final text):
          final fontSize =
              (baseStyle.fontSize ?? 13.5) +
              (level == 1
                  ? 2.5
                  : level == 2
                  ? 1.5
                  : 0.5);
          children.add(
            Text.rich(
              TextSpan(
                children: buildRichMarkdownInlineSpans(
                  text,
                  baseStyle.copyWith(
                    fontSize: fontSize,
                    fontWeight: FontWeight.w700,
                    height: 1.35,
                  ),
                  isDark: isDark,
                  isMine: isMine,
                  onOpenUrl: onOpenUrl,
                  onOpenLink: onOpenLink,
                ),
              ),
            ),
          );
        case _MdRuleBlock():
          children.add(
            Divider(
              height: 6,
              thickness: 0.8,
              color: (baseStyle.color ?? Colors.grey).withValues(alpha: 0.18),
            ),
          );
        case _MdCodeBlock(:final code, :final language):
          children.add(_buildCodeCard(code, language));
        case _MdTableBlock(:final headers, :final alignments, :final rows):
          children.add(_buildTableCard(headers, alignments, rows));
      }
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: children,
    );
  }

  Widget _buildCodeCard(String code, String language) {
    return _CopyableCodeCard(
      code: code,
      language: language,
      baseStyle: baseStyle,
      isDark: isDark,
      isMine: isMine,
    );
  }

  Widget _buildTableCard(
    List<String> headers,
    List<_TableAlign> alignments,
    List<List<String>> rows,
  ) {
    final fg =
        baseStyle.color ?? (isDark ? AppColors.darkText : AppColors.lightText);
    final borderColor = fg.withValues(alpha: isDark ? 0.18 : 0.15);
    final headerBg = isMine
        ? Colors.black.withValues(alpha: 0.09)
        : (isDark
              ? Colors.white.withValues(alpha: 0.08)
              : const Color(0xFFF1F5F9));
    final stripeBg = isMine
        ? Colors.black.withValues(alpha: 0.03)
        : (isDark
              ? Colors.white.withValues(alpha: 0.03)
              : const Color(0xFFF8FAFC));
    final cellFontSize = ((baseStyle.fontSize ?? 13.5) - 1.2).clamp(11.5, 14.0);
    final cellStyle = baseStyle.copyWith(fontSize: cellFontSize, height: 1.32);
    final headerStyle = cellStyle.copyWith(fontWeight: FontWeight.w700);

    TextAlign toTextAlign(_TableAlign a) => switch (a) {
      _TableAlign.left => TextAlign.left,
      _TableAlign.center => TextAlign.center,
      _TableAlign.right => TextAlign.right,
    };

    return Container(
      key: const ValueKey('md-table-container'),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: borderColor, width: 0.8),
      ),
      clipBehavior: Clip.antiAlias,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Table(
          defaultColumnWidth: const IntrinsicColumnWidth(),
          defaultVerticalAlignment: TableCellVerticalAlignment.middle,
          border: TableBorder.symmetric(
            inside: BorderSide(color: borderColor, width: 0.6),
          ),
          children: [
            TableRow(
              decoration: BoxDecoration(color: headerBg),
              children: [
                for (var c = 0; c < headers.length; c++)
                  ConstrainedBox(
                    constraints: const BoxConstraints(
                      minWidth: 52,
                      maxWidth: 220,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 7,
                      ),
                      child: Text.rich(
                        TextSpan(
                          children: buildRichMarkdownInlineSpans(
                            headers[c],
                            headerStyle,
                            isDark: isDark,
                            isMine: isMine,
                            onOpenUrl: onOpenUrl,
                            onOpenLink: onOpenLink,
                          ),
                        ),
                        textAlign: toTextAlign(alignments[c]),
                      ),
                    ),
                  ),
              ],
            ),
            for (var r = 0; r < rows.length; r++)
              TableRow(
                decoration: r.isOdd ? BoxDecoration(color: stripeBg) : null,
                children: [
                  for (var c = 0; c < headers.length; c++)
                    ConstrainedBox(
                      constraints: const BoxConstraints(
                        minWidth: 52,
                        maxWidth: 240,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6.5,
                        ),
                        child: Text.rich(
                          TextSpan(
                            children: buildRichMarkdownInlineSpans(
                              c < rows[r].length ? rows[r][c] : '',
                              cellStyle,
                              isDark: isDark,
                              isMine: isMine,
                              onOpenUrl: onOpenUrl,
                              onOpenLink: onOpenLink,
                            ),
                          ),
                          textAlign: toTextAlign(alignments[c]),
                        ),
                      ),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

class _CopyableCodeCard extends StatefulWidget {
  const _CopyableCodeCard({
    required this.code,
    required this.language,
    required this.baseStyle,
    required this.isDark,
    required this.isMine,
  });

  final String code;
  final String language;
  final TextStyle baseStyle;
  final bool isDark;
  final bool isMine;

  @override
  State<_CopyableCodeCard> createState() => _CopyableCodeCardState();
}

class _CopyableCodeCardState extends State<_CopyableCodeCard> {
  bool _copied = false;
  Timer? _resetTimer;

  @override
  void dispose() {
    _resetTimer?.cancel();
    super.dispose();
  }

  Future<void> _copyCode() async {
    await Clipboard.setData(ClipboardData(text: widget.code));
    if (!mounted) return;
    _resetTimer?.cancel();
    setState(() => _copied = true);
    _resetTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) {
        setState(() => _copied = false);
      }
    });
    final isKo = Localizations.maybeLocaleOf(context)?.languageCode == 'ko';
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          duration: const Duration(milliseconds: 1600),
          content: Text(isKo ? '복사됨' : 'Copied'),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    final bg = widget.isMine
        ? Colors.black.withValues(alpha: 0.08)
        : (widget.isDark
              ? Colors.black.withValues(alpha: 0.28)
              : const Color(0xFFF1F5F9));
    final fg =
        widget.baseStyle.color ??
        (widget.isDark ? AppColors.darkText : AppColors.lightText);
    final mutedFg = fg.withValues(alpha: widget.isDark ? 0.78 : 0.72);
    final border = fg.withValues(alpha: 0.16);
    final isKo = Localizations.maybeLocaleOf(context)?.languageCode == 'ko';
    final copyTooltip = _copied
        ? (isKo ? '복사됨' : 'Copied')
        : (isKo ? '코드 복사' : 'Copy code');

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: border, width: 0.8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(10, 0, 2, 0),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(color: fg.withValues(alpha: 0.10), width: 0.7),
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    widget.language.isNotEmpty ? widget.language : 'code',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: widget.baseStyle.copyWith(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: mutedFg,
                    ),
                  ),
                ),
                Semantics(
                  button: true,
                  label: copyTooltip,
                  child: Tooltip(
                    message: copyTooltip,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        minWidth: 48,
                        minHeight: 40,
                      ),
                      child: InkWell(
                        key: const ValueKey('code-block-copy-btn'),
                        borderRadius: BorderRadius.circular(8),
                        onTap: _copyCode,
                        child: Center(
                          widthFactor: 1.0,
                          heightFactor: 1.0,
                          child: Icon(
                            _copied ? Icons.check_rounded : Icons.copy_rounded,
                            size: 15,
                            color: _copied
                                ? (widget.isDark
                                      ? AppColors.emerald
                                      : AppColors.emeraldLightText)
                                : mutedFg,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
            child: Text(
              widget.code,
              style: widget.baseStyle.copyWith(
                fontFamily: 'monospace',
                fontSize: (widget.baseStyle.fontSize ?? 13.5) - 1.2,
                height: 1.42,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
