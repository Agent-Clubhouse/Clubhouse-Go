# Visual design rules

Standing rules for all iOS UI in this repository, for agents and people alike.

## No left-border accent stripes

Never put a thick colored accent stripe on the leading edge of a rounded card, list row, callout, banner,
panel or sheet (approval, question, tool and settings cards included). This covers any way of drawing it: a
leading overlay, a narrow bar in an `HStack`, an offset background, a one-sided border or a `CALayer`.

To show state or emphasis, use one of these instead:

- a uniform border on all sides (`strokeBorder`), hairline to 1 pt for decoration;
- a subtle surface or material tint;
- typography, a symbol, a badge or a small status dot.

Never rely on color alone; keep the meaning in text, a symbol or the accessibility label.

The thin neutral bar beside a Markdown blockquote (`>`) in running text is a quotation mark, not a card accent,
and is allowed. Keep it neutral, and don't reuse it to decorate or color-code anything else. Progress bars,
chart marks and status dots are not accent stripes.
