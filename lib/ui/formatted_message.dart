import 'package:flutter/material.dart';

final _headingRe = RegExp(r'^(\s*)(#{1,6})\s+(.*)$');
final _bulletRe = RegExp(r'^(\s*)[-*+]\s+(.*)$');
final _thinkTagRe = RegExp(r'</?think>');
final _inlineTokenRe = RegExp(
  r'`([^`]+)`|\*\*(.+?)\*\*|__(.+?)__|~~(.+?)~~|(?<!\*)\*([^*]+)\*(?!\*)',
);

/// Produces the clean, human-readable text matching how [buildFormattedMessageSpan]
/// displays [raw] (stripping Markdown syntax markers, code-fence delimiters,
/// and `<think>` tags while preserving readable structure).
String formattedPlainText(String raw) {
  if (raw.isEmpty) return '';
  final lines = raw.replaceAll('\r\n', '\n').split('\n');
  final out = <String>[];
  var inCodeFence = false;

  for (final line in lines) {
    final trimmed = line.trim();
    if (trimmed.startsWith('```')) {
      inCodeFence = !inCodeFence;
      continue;
    }
    if (inCodeFence) {
      out.add(line);
      continue;
    }
    if (trimmed == '<think>' || trimmed == '</think>') {
      continue;
    }
    final cleanedLine = line.replaceAll(_thinkTagRe, '');

    final headingMatch = _headingRe.firstMatch(cleanedLine);
    if (headingMatch != null) {
      out.add(_stripInlineMarkdown(headingMatch.group(3)!));
      continue;
    }
    final bulletMatch = _bulletRe.firstMatch(cleanedLine);
    if (bulletMatch != null) {
      out.add(
        '${bulletMatch.group(1)}• ${_stripInlineMarkdown(bulletMatch.group(2)!)}',
      );
      continue;
    }
    out.add(_stripInlineMarkdown(cleanedLine));
  }

  return out.join('\n').trim();
}

String _stripInlineMarkdown(String text) {
  return text.replaceAllMapped(_inlineTokenRe, (match) {
    for (var i = 1; i <= 5; i++) {
      final group = match.group(i);
      if (group != null) return group;
    }
    return match.group(0)!;
  });
}

/// Builds a rich, selectable [TextSpan] rendering Markdown formatting
/// (headings, bullets, fenced code blocks, inline code, bold, italic,
/// strikethrough, and `<think>` reasoning sections).
TextSpan buildFormattedMessageSpan(
  String raw, {
  required TextStyle baseStyle,
  required ColorScheme colorScheme,
}) {
  if (raw.isEmpty) return TextSpan(text: '', style: baseStyle);

  final children = <InlineSpan>[];
  final lines = raw.replaceAll('\r\n', '\n').split('\n');
  var inCodeFence = false;
  var inThinking = false;
  final codeStyle = baseStyle.copyWith(
    fontFamily: 'monospace',
    fontSize: (baseStyle.fontSize ?? 14) * 0.92,
    backgroundColor: colorScheme.surfaceContainerHighest,
    color: colorScheme.onSurface,
  );
  final thinkStyle = baseStyle.copyWith(
    fontStyle: FontStyle.italic,
    color: colorScheme.onSurfaceVariant,
  );

  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    final trimmed = line.trim();
    final suffix = i < lines.length - 1 ? '\n' : '';

    if (trimmed.startsWith('```')) {
      inCodeFence = !inCodeFence;
      if (inCodeFence && trimmed.length > 3) {
        children.add(
          TextSpan(
            text: '${trimmed.substring(3).trim()}\n',
            style: baseStyle.copyWith(
              fontSize: (baseStyle.fontSize ?? 14) * 0.8,
              fontWeight: FontWeight.w600,
              color: colorScheme.primary,
            ),
          ),
        );
      }
      continue;
    }

    if (inCodeFence) {
      if (line.isNotEmpty) {
        children.add(TextSpan(text: line, style: codeStyle));
      }
      if (suffix.isNotEmpty) {
        children.add(TextSpan(text: suffix, style: baseStyle));
      }
      continue;
    }

    if (trimmed == '<think>') {
      inThinking = true;
      continue;
    }
    if (trimmed == '</think>') {
      inThinking = false;
      continue;
    }

    if (line.contains('<think>') || line.contains('</think>')) {
      var cursor = 0;
      for (final m in _thinkTagRe.allMatches(line)) {
        if (m.start > cursor) {
          final seg = line.substring(cursor, m.start);
          children.addAll(
            _parseInlineSpans(
              seg,
              inThinking ? thinkStyle : baseStyle,
              colorScheme,
            ),
          );
        }
        inThinking = m.group(0) == '<think>';
        cursor = m.end;
      }
      final tail = line.substring(cursor);
      if (tail.isNotEmpty || suffix.isNotEmpty) {
        children.addAll(
          _parseInlineSpans(
            '$tail$suffix',
            inThinking ? thinkStyle : baseStyle,
            colorScheme,
          ),
        );
      }
      continue;
    }

    final lineBase = inThinking ? thinkStyle : baseStyle;

    final heading = _headingRe.firstMatch(line);
    if (heading != null) {
      final level = heading.group(2)!.length;
      final scale = switch (level) {
        1 => 1.28,
        2 => 1.16,
        _ => 1.06,
      };
      final hStyle = lineBase.copyWith(
        fontWeight: FontWeight.w700,
        fontSize: (lineBase.fontSize ?? 14) * scale,
      );
      children.addAll(
        _parseInlineSpans(
          '${heading.group(3)!}$suffix',
          hStyle,
          colorScheme,
        ),
      );
      continue;
    }

    final bullet = _bulletRe.firstMatch(line);
    if (bullet != null) {
      children.add(TextSpan(text: '${bullet.group(1)}• ', style: lineBase));
      children.addAll(
        _parseInlineSpans(
          '${bullet.group(2)!}$suffix',
          lineBase,
          colorScheme,
        ),
      );
      continue;
    }

    children.addAll(_parseInlineSpans('$line$suffix', lineBase, colorScheme));
  }

  return TextSpan(style: baseStyle, children: children);
}

List<InlineSpan> _parseInlineSpans(
  String text,
  TextStyle style,
  ColorScheme colorScheme,
) {
  final spans = <InlineSpan>[];
  var cursor = 0;
  for (final match in _inlineTokenRe.allMatches(text)) {
    if (match.start > cursor) {
      spans.add(
        TextSpan(text: text.substring(cursor, match.start), style: style),
      );
    }
    if (match.group(1) != null) {
      spans.add(
        TextSpan(
          text: match.group(1),
          style: style.copyWith(
            fontFamily: 'monospace',
            fontSize: (style.fontSize ?? 14) * 0.92,
            backgroundColor: colorScheme.surfaceContainerHighest,
          ),
        ),
      );
    } else if (match.group(2) != null || match.group(3) != null) {
      spans.add(
        TextSpan(
          text: match.group(2) ?? match.group(3),
          style: style.copyWith(fontWeight: FontWeight.w700),
        ),
      );
    } else if (match.group(4) != null) {
      spans.add(
        TextSpan(
          text: match.group(4),
          style: style.copyWith(decoration: TextDecoration.lineThrough),
        ),
      );
    } else if (match.group(5) != null) {
      spans.add(
        TextSpan(
          text: match.group(5),
          style: style.copyWith(fontStyle: FontStyle.italic),
        ),
      );
    }
    cursor = match.end;
  }
  if (cursor < text.length) {
    spans.add(TextSpan(text: text.substring(cursor), style: style));
  }
  return spans;
}

/// Formatted message widget used for both user input and model output.
///
/// Set [selectable] to `false` when already enclosed in a shared
/// [SelectionArea] (such as the chat transcript) to avoid allocating a heavy
/// `EditableText`/`FocusNode` per message bubble.
class FormattedMessageText extends StatelessWidget {
  const FormattedMessageText(
    this.raw, {
    super.key,
    this.style,
    this.selectable = true,
  });

  final String raw;
  final TextStyle? style;
  final bool selectable;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final base = style ?? theme.textTheme.bodyMedium ?? const TextStyle();
    final span = buildFormattedMessageSpan(
      raw,
      baseStyle: base,
      colorScheme: theme.colorScheme,
    );
    if (!selectable) {
      return Text.rich(span);
    }
    return SelectableText.rich(span);
  }
}
