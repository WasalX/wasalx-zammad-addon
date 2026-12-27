# WasalX Zammad add-on design

This document describes the visual and interaction contract for the package-owned Zammad surfaces. Zammad's maintained design system remains the host contract. The add-on adds only the tokens and styles under `zammad-package/app/frontend/shared/wasalx/` and reuses Zammad components where they provide the needed behavior.

## Product experience

WasalX surfaces help a support agent understand a WhatsApp conversation, its delivery state, and the next safe action. Keep the interface compact, scannable, and recoverable. Show the current state with a clear label, icon, or status text. Put detailed diagnostics behind an intentional action or a native accessible disclosure.

## Language and direction

- All user-facing copy comes from the English or Arabic translation catalogue. Keep both catalogues in sync.
- Arabic is a first-class RTL experience. Use logical spacing and alignment utilities, `dir="auto"` for user content, and `bdi` for phone numbers, identifiers, and other embedded LTR values.
- Do not expose raw provider names, IDs, JSON, stack traces, or server error text in agent-facing copy unless the host contract explicitly requires that label.

## Accessibility

- Target WCAG 2.2 AA for every changed surface in desktop and mobile layouts.
- Every interactive control has a stable accessible name, keyboard access, and a visible `:focus-visible` treatment. Icons that carry no meaning are hidden from assistive technology.
- Use semantic regions, headings, status or alert roles, and `aria-busy` only for the region that is actually loading. Never communicate state by color alone.
- Keep touch targets at least 44 by 44 CSS pixels on coarse pointers. Respect reduced-motion preferences.
- Verify changed UI in both English and Arabic, including RTL, with the component tests and a real browser when the change affects a rendered journey.

## Layout and state

- Use the host's spacing, typography, color, and dark-mode utilities. New colors belong in the shared WasalX token file instead of literal values in components.
- Keep panels and conversations readable at narrow widths. A two-pane view may collapse to one pane on mobile, with a clear way back to the list.
- Every asynchronous view has explicit loading, empty, success, and failure states. Preserve safe local state when an upstream request fails and give transient failures one clear recovery action.
- Keep status messages short and adjacent to the affected content. Do not repeat the same warning in multiple places.

## Review checklist

Before opening a pull request, check keyboard navigation, focus recovery, accessible names, contrast, English and Arabic copy, RTL mirroring, mobile layout, loading and failure states, and reduced motion. Add or update component coverage for each behavior change.
