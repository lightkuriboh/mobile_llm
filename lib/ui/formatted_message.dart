import 'package:flutter/material.dart';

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
    final cleanedLine = line
        .replaceAll('<think>', '')
        .replaceAll('</think>', '');

    final headingMatch = RegExp(r'^(\s*)#{1,6}\s+(.*)$').firstMatch(cleanedLine);
    if (headingMatch != null) {
      out.add(_stripInlineMarkdown(headingMatch.group(2)!));
      continue;
    }
    final bulletMatch = RegExp(r'^(\s*)[-*+]\s+(.*)$').firstMatch(cleanedLine);
    if (bulletMatch != null) {
      out.add('${bulletMatch.group(1)}• ${_stripInlineMarkdown(bulletMatch.group(2)!)}');
      continue;
    }
    out.add(_stripInlineMarkdown(cleanedLine));
  }

  return out.join('\n').trim();
}

String _stripInlineMarkdown(String text) {
  var result = text;
  result = result.replaceAllMapped(
    RegExp(r'`([^`]+)`'),
    (m) => m.group(1)!,
  );
  result = result.replaceAllMapped(
    RegExp(r'\*\*(.+?)\*\*|__(.+?)__'),
    (m) => (m.group(1) ?? m.group(2))!,
  );
  result = result.replaceAllMapped(
    RegExp(r'~~(.+?)~~'),
    (m) => m.group(1)!,
  );
  result = result.replaceAllMapped(
    RegExp(r'(?<!\*)\*([^*]+)\*(?!\*)|(?<!_)_([^_]+)_(?!_)'),
    (m) => (m.group(1) ?? m.group(2))!,
  );
  return result;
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
      children.add(TextSpan(text: '$line$suffix', style: codeStyle));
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

    var effective = line;
    if (effective.contains('<think>')) {
      inThinking = true;
      effective = effective.replaceAll('<think>', '');
    }
    final closingThink = effective.contains('</think>');
    if (closingThink) {
      effective = effective.replaceAll('</think>', '');
    }

    final lineBase = inThinking ? thinkStyle : baseStyle;

    final heading = RegExp(r'^(\s*)(#{1,6})\s+(.*)$').firstMatch(effective);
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
      if (closingThink) inThinking = false;
      continue;
    }

    final bullet = RegExp(r'^(\s*)[-*+]\s+(.*)$').firstMatch(effective);
    if (bullet != null) {
      children.add(TextSpan(text: '${bullet.group(1)}• ', style: lineBase));
      children.addAll(
        _parseInlineSpans(
          '${bullet.group(2)!}$suffix',
          lineBase,
          colorScheme,
        ),
      );
      if (closingThink) inThinking = false;
      continue;
    }

    children.addAll(
      _parseInlineSpans('$effective$suffix', lineBase, colorScheme),
    );
    if (closingThink) inThinking = false;
  }

  return TextSpan(style: baseStyle, children: children);
}

final _inlineTokenRe = RegExp(
  r'`([^`]+)`|\*\*(.+?)\*\*|__(.+?)__|~~(.+?)~~|(?<!\*)\*([^*]+)\*(?!\*)',
);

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

/// Selectable formatted message widget used for both user input and model output.
class FormattedMessageText extends StatelessWidget {
  const FormattedMessageText(
    this.raw, {
    super.key,
    this.style,
  });

  final String raw;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final base = style ?? theme.textTheme.bodyMedium ?? const TextStyle();
    return SelectableText.rich(
      buildFormattedMessageSpan(
        raw,
        baseStyle: base,
        colorScheme: theme.colorScheme,
      ),
    );
  }
}
