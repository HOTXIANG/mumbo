# Moderation Console, Ban Manager, Registered Users & Channel Role/ACL UI Reference (Apple Benchmark)

> **Source baseline:** `clients/apple/` (macOS 14+ / iOS 17+, SwiftUI + Liquid Glass / Material layering, synthetic demo data only).  
> **Issue:** `#326` (Apple-first implementation & interaction spec; depends on `#209`, `#316`, `#318`).  
> **Cross-platform mandate:** Android, Windows, Linux, and optional Web clients MUST replicate these layout proportions, surface materials, semantic colors, and state invariants using their native UI SDKs per [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) and [`docs/ui-reference/neomumble/design-tokens.md`](../neomumble/design-tokens.md).

---

## 1. Visual & Screenshot Archive Status

> **Note:** Light/Dark offscreen `ImageRenderer` PNG captures require a macOS 14+ / Xcode runner. Synthetic capture fixtures and screenshot generation are tracked as a follow-up capture step on the macOS CI/capture environment per `docs/UI_DESIGN_RULES.md` §3. All layout metrics, semantic colors, and state machines below are authoritative from the implemented SwiftUI views.

---

## 2. Surfaces & Layout Metrics

| Surface / Component | View Type | Dimensions / Corner Radius / Padding | Typography & Semantic Colors |
| --- | --- | --- | --- |
| Moderation Console Toolbar Menu | `Menu` (`shield` / `shield.lefthalf.filled`) | Standard toolbar item | Signed out: `.primary` (`shield`); Signed in: `Color.accentColor` (`shield.lefthalf.filled`) |
| Operator Auth Sheet (`AdminAuthSheet`) | Grouped `Form` in `NavigationStack` | macOS min `420×260pt` | Role pill: `admin` `.red`, `moderator` `.orange`, `viewer` `.blue` (`@0.16` capsule background) |
| Move-to-Channel Floating Target Bar (`MoveParticipantTargetBar`) | Bottom overlay in `ChannelTreeView` | `GlassEffectModifier(cornerRadius: 14)`, padding `12h / 9v`, outer inset `10pt` | Icon `arrow.right.arrow.left.circle.fill` (`Color.accentColor`), title `.caption.weight(.semibold)`, subtitle `.caption2` (`.secondary`), `.bordered` `Cancel` button |
| Eligible Move Destination Row | `ChannelRowView` (`isMoveTarget`) | `TintedGlassRowModifier` + dashed `1.25pt` (`[5, 3]`) `Color.accentColor@0.65` border, corner radius `12pt` | Single tap commits move; participant's current channel is excluded |
| Kick / Ban Modal (`ParticipantKickBanSheet`) | Grouped `Form` in `NavigationStack` | macOS min `420×260pt` (Kick) / `420×340pt` (Ban) | Destructive primary button (`Kick…` / `Ban…`) opens secondary confirmation `.alert` |
| Ban List Sheet (`BanListSheet`) | Search bar + `Expired` toggle + `List` | macOS min `620×460pt`; search box `systemGray5`, radius `8pt` | Identity: `person.fill.xmark`; IPv4/IPv6 CIDR capsule: `.orange@0.14` (`network`); Masked IP capsule: `.secondary@0.14` (`eye.slash.fill`); Permanent label `.red` |
| Ban Editor Sheet (`BanEditorSheet`) | Grouped `Form` in `NavigationStack` | macOS min `460×360pt` | Live CIDR feedback: valid `.green` (`checkmark.circle.fill` + canonical CIDR), invalid `.red` (`xmark.octagon.fill`) |
| Registered Users Sheet (`RegisteredUsersSheet`) | Search bar + Status picker (`115pt`) + `List` | macOS min `640×480pt` | Role pills: `Color.accentColor@0.14` capsule; Deactivated badge: `.red@0.14` capsule; version tag `.caption2.monospacedDigit()` `.tertiary` |
| Channel Edit Sheet — `Roles & ACL` Tab (`ChannelEditSheet`) | Segmented `General` / `Roles & ACL` picker + Grouped `Form` | macOS min `540×480pt`; tri-state segmented picker width `195pt` | Inherited section header `lock.fill`, source badge `Inherited from #<name>` (`secondary@0.14`); allow chip `.green@0.10`, deny chip `.red@0.10` |
| `409 version_conflict` Banner (`VersionConflictBannerView`) | Inline alert strip | Padding `10pt`, corner radius `10pt`, border `1pt` `.orange@0.32`, background `.orange@0.14` | Icon `exclamationmark.arrow.triangle.2.circlepath` (`.orange`), `.borderedProminent` `Reload Latest` button |

### Motion & Haptics
- Move-to-Channel floating bar transition: `.spring(response: 0.25, dampingFraction: 0.86)` with `.move(edge: .bottom).combined(with: .opacity)`.
- Confirming moderation actions calls `InteractionFeedback.action()`; cancelling or discarding drafts calls `InteractionFeedback.cancel()`.

---

## 3. Interaction, Security & State Invariants

1. **In-Memory Operator Credentials Only**: Operator tokens entered in `AdminAuthSheet` are never written to `UserDefaults`, Keychain, logs, or error banners, and are immediately cleared on `logoutAdmin()` or `disconnectFromServer()`.
2. **Participant Context Menu (`ChannelTreeView`)**:
   - Available only when `store.canModerateParticipants` (`moderator` or `admin`).
   - **Move to Channel…**: activates `moveTargetParticipant`, displays the cancellable floating bar, highlights eligible destination channels, and calls `POST /api/v1/admin/rooms/{roomName}/participants/{identity}/move`.
   - **Server Mute / Deafen**: invokes `POST .../mute` and `POST .../deafen`. When a participant is server-deafened, the Server Mute action is disabled (`"Server Muted (Deafened)"`) to match server `409` enforcement; undeafening preserves prior server-mute intent (`was_muted_before_deafen`).
   - **Priority Speaker**: toggles priority speaker state and updates `voiceTransport.setPrioritySpeakerOverrides(...)` for real-time ducking.
   - **Destructive Actions Require Secondary Confirmation**: Kick, Ban, Reset Target User Bio (`DELETE /api/v1/admin/users/{id}/bio`), Delete Ban, and Delete Registered User all present a secondary confirmation `.alert` before invoking control-plane APIs.
3. **Strict IPv4/IPv6 CIDR Validation (`MumboCIDRValidator`)**:
   - Uses POSIX `inet_pton` / `inet_ntop` with strict dotted-quad IPv4 checks, host-bit masking, and IPv4-mapped IPv6 (`::ffff:0:0/96`) unmapping matching server `net/netip` rules.
   - Rejects malformed IPv6/IPv4 (`:::`, `2001:db8:::1`, `gggg::1`, `010.0.0.1`, `10.1`), zone IDs (`%en0`), wildcard `/0`, and IPv4-mapped prefixes `< /96` — **never collapsing invalid input to `::` or `0.0.0.0`**.
   - Non-admin roles (`viewer`, `moderator`) see masked `ip_cidr` values as returned by the server with an `eye.slash.fill` indicator; IP/CIDR editing is disabled for non-admins.
4. **Optimistic Concurrency (`If-Match` / `409 version_conflict`)**:
   - Ban edit/delete, Registered User edit/delete, and Channel Role Override `PUT` send strong `If-Match: "<version>"` headers.
   - HTTP `409` with `error.code == "version_conflict"` renders `VersionConflictBannerView` with a one-tap `Reload Latest` action.
5. **Confirmed Server-Side User Deletion**:
   - `deleteRegisteredUser(userID:expectedVersion:)` calls `DELETE /api/v1/admin/users/{userId}` and removes the user from `store.registeredUsers` **only** when the server returns `deleted: true`.
6. **Channel Role/ACL Draft Isolation (`ChannelRoleOverrideDraft`)**:
   - All edits in `ChannelEditSheet` (`Roles & ACL` tab) mutate only the local `aclDraft` struct until `Save ACL` is tapped.
   - `Cancel` or `Discard Draft` restores the original server snapshot without mutating server or store state.
   - Inherited ancestor overrides are displayed in a dedicated read-only section (`lock.fill`).

---

## 4. Accessibility / VoiceOver Labels

- Toolbar Moderation Console: `"Moderation Console"`.
- Move-to-Channel floating bar: `"Move <displayName>. Tap a destination channel or cancel."`; Cancel button: `"Cancel moving <displayName>"`.
- Ban CIDR field: `"IPv4 or IPv6 CIDR"`; validation label announces canonical valid CIDR or exact validation error.
- Inherited ACL rows: `.accessibilityElement(children: .combine)` with `"Read-only inherited override for <Role> from <Channel>"`.
- Destructive delete buttons in lists: `"Delete ban"`, `"Delete <displayName>"`, `"Remove <Role> override"`.
