# WasalX Zammad add-on design

Rules for the UI this package adds inside Zammad: the ticket sidebar, ticket operations, the Groups page and the reply composer. The platform's [DESIGN.md](https://github.com/WasalX/wasalx-platform/blob/main/DESIGN.md) owns the WasalX look, voice and accessibility targets. This file covers only what differs inside Zammad. If it disagrees with the code, the code wins and this file is fixed in the same PR.

## Fit into Zammad

- Reuse Zammad's components, utility classes, spacing and dark mode first. Add package UI only at a supported plugin or route.
- Take WasalX colors from [tokens.css](zammad-package/app/frontend/shared/wasalx/tokens.css). Its values match the platform's [design tokens](https://github.com/WasalX/wasalx-platform/blob/main/app/design-system/tokens.css), so change the platform first and never put a literal color in a component.
- Keep fixes for native Zammad accessibility defects in [accessibility.css](zammad-package/app/frontend/shared/wasalx/accessibility.css). Match native roles and attributes, not utility classes, and remove each fix when Zammad ships its own.

## Language and direction

- Write labels in English through Zammad's `$t` helper and add the Arabic for each in the [Arabic catalogue](zammad-package/i18n/wasalx.ar.po), unless Zammad already translates it. The [English catalogue](zammad-package/i18n/wasalx.en-us.po) holds only keyed messages and overrides, not every label. Add a migration when installed systems must sync new text.
- Use logical properties (`inline`, `block`, `start`, `end`), `dir="auto"` for customer text and `<bdi>` for phone numbers and identifiers.
- Never show raw provider errors, stack traces or JSON to an agent. Say what happened and what to do next.

## State and accessibility

- Show state with an icon, a short label or a count, and keep explanations in a tooltip or disclosure. Never rely on color alone or repeat one warning on the same screen.
- Give every asynchronous view loading, empty and failure states. Keep the agent's draft when a request fails, and offer one clear retry.
- Meet WCAG 2.2 AA in light and dark themes: an accessible name, keyboard access and a visible focus ring on every control, and 44 px targets on coarse pointers.
- Stop motion under `prefers-reduced-motion`.

## Reply composer

Use Zammad’s **Message** label and the package’s **Reply with text** action for direct text handoffs. Show the action only after the ticket’s `reply-eligibility` endpoint confirms `direct_text_reply: true` for the exact destination, source message and current ticket group. The platform must authorize the destination again at send time. Ticket identifiers cannot establish public or private comment visibility. Keep attachments, quoted replies, outgoing previews and template recovery on the WhatsApp path. Leave email and notes to Zammad.

## Verify

Cover changed behavior in the [component tests](tests/zammad-sidebar-component/), then check the changed screen in a real browser in English and Arabic (RTL).
