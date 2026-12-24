#!/usr/bin/env python3
"""Offline regression checks for the floating conversation orb (悬浮对话球).

Two layers; every anchor is required, and a missing or duplicated anchor fails explicitly:

1. Static invariants (read-only; comments and strings are masked before code is matched):
   - AppSettings.swift: `floatingChatOrbEnabled` is off by default and still reads back off when the
     stored key is unset.
   - ConversationSettingsPage.swift: `FloatingOrbSettingsSection()` sits right before
     `QuickChatSettingsSection()`, and the section's switch binds to the setting.
   - Localizable.xcstrings: the new orb strings carry a translated zh-Hans value, every title/detail
     literal of FloatingOrbSettingsSection.swift is translated, and the existing "Unpin" still reads 取消置顶.
   - FloatingOrbView.swift, FloatingOrbMotionLayer.swift & FloatingOrbMistEngine.swift: hues come from
     FloatingOrbBrandPalette (never ThemeManager.spec.accent / Chrome.accent), zero TimelineView anywhere
     (zero main-thread per-frame wakeups; pre-baked 3-layer silky mist textures are cached once and
     rotated exclusively via WindowServer Core Animation with Low Power Mode, thermal, occlusion, and
     Reduce Motion pausing, never gated on NSApp.isActive), the crystal glass sphere avoids Glass.regular
     `.floatingGlass(` muddying over dark wallpapers, and the status badge is a sibling of the shell
     outside its circular clip.
   - FloatingOrbPodView.swift: FloatingOrbBoundThreadBody disables the 72pt main-window TimelineTopFade
     (`usesTimelineTopFade: false`) and uses a compact scroll-gated top edge mask (`FloatingOrbPodTopFadeMask`);
     FloatingOrbPodBackdrop keeps hit-testing enabled (no `.allowsHitTesting(false)`) so transparent glass
     surfaces stay in WindowServer's event shape for wheel/trackpad scrolling, while the exterior shadow mask
     keeps `.allowsHitTesting(false)`.
   - FloatingOrbPanels.swift / FloatingOrbController.swift: a non-activating panel that survives
     deactivation and hiding and joins every application and full-screen auxiliaries
     (.nonactivatingPanel, hidesOnDeactivate = false, canHide = false, .canJoinAllApplications,
     .fullScreenAuxiliary); no collectionBehavior literal mixes .stationary with .transient or
     .canJoinAllSpaces with .moveToActiveSpace; FloatingOrbPodPanel subclasses DCDisplayCycleGuardedPanel;
     a hidden pod unloads `contentView = nil` on a later run-loop turn; hover tracking stays scoped to the
     orb hit rect (no .inVisibleRect); animation pauses on Low Power Mode / thermal throttling; hidden
     model changes defer thread scans until shown; AppDelegate's applicationShouldHandleReopen consults
     isMainVisible.
2. Behavior fixture: compiles the production FloatingOrbTypes.swift, FloatingOrbVisibilityPolicy.swift
   and FloatingOrbGeometry.swift together with a driver main.swift (`xcrun swiftc -O`, Swift 6, macOS 15
   target) inside a temporary directory and runs it. It covers every FloatingOrbVisibilityPolicy.evaluate
   scenario with negative controls (ignoring the Stage Manager thumbnail scale, coverage, miniaturization
   or the NSOpenPanel exemption would misjudge the orb as hidden), exact union-area coverage (two identical
   quarter covers are 25%, never 50%), FloatingOrbThreadSelector priority / fallback / quick-switch rules,
   and FloatingOrbGeometry (shared display edges, 12pt edge snap, unplugged-display fallback, four-quadrant
   pod frames, small-screen clamp, overlapsOrb, peek containment).
   No app launch, network, Keychain or user data: the driver never calls FloatingOrbWindowProbe, which is
   the only production entry point that reads the WindowServer and the WindowManager preferences.
"""
from pathlib import Path
import json
import platform
import re
import subprocess
import sys
import tempfile
import traceback

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

APP_SETTINGS = 'Tivano/App/AppSettings.swift'
APP_MODEL = 'Tivano/App/AppModel.swift'
APP_DELEGATE = 'Tivano/App/AppDelegate.swift'
CONVERSATION_PAGE = 'Tivano/App/Views/Settings/ConversationSettingsPage.swift'
ORB_SETTINGS_SECTION = 'Tivano/App/Views/Settings/FloatingOrbSettingsSection.swift'
CATALOG = 'Tivano/Resources/Localizable.xcstrings'
ORB_TYPES = 'Tivano/UI/FloatingOrb/FloatingOrbTypes.swift'
ORB_VIEW = 'Tivano/UI/FloatingOrb/FloatingOrbView.swift'
ORB_MIST_ENGINE = 'Tivano/UI/FloatingOrb/FloatingOrbMistEngine.swift'
ORB_MOTION_LAYER = 'Tivano/UI/FloatingOrb/FloatingOrbMotionLayer.swift'
VISIBILITY_POLICY = 'Tivano/App/FloatingOrb/FloatingOrbVisibilityPolicy.swift'
GEOMETRY = 'Tivano/App/FloatingOrb/FloatingOrbGeometry.swift'
PANELS = 'Tivano/App/FloatingOrb/FloatingOrbPanels.swift'
POD_VIEW = 'Tivano/App/FloatingOrb/FloatingOrbPodView.swift'
CONTROLLER = 'Tivano/App/FloatingOrb/FloatingOrbController.swift'
GUARDED_WINDOW_H = 'Tivano/App/Window/DCDisplayCycleGuardedWindow.h'
GUARDED_WINDOW_M = 'Tivano/App/Window/DCDisplayCycleGuardedWindow.m'

PANEL_FILES = (PANELS, CONTROLLER)
FIXTURE_SOURCES = (ORB_TYPES, VISIBILITY_POLICY, GEOMETRY)
STATIC_SOURCES = (
    APP_SETTINGS, APP_MODEL, APP_DELEGATE, CONVERSATION_PAGE, ORB_SETTINGS_SECTION, CATALOG,
    ORB_TYPES, ORB_VIEW, ORB_MIST_ENGINE, ORB_MOTION_LAYER, VISIBILITY_POLICY, GEOMETRY, PANELS, POD_VIEW, CONTROLLER,
    GUARDED_WINDOW_H, GUARDED_WINDOW_M,
)

REQUIRED_ORB_STRINGS = (
    'Floating chat orb',
    'Show over other apps',
    'Switch chat',
    'Collapse to orb',
    'Open Tivano',
    'Turn off floating chat orb',
)
REQUIRED_UNPIN_ZH_HANS = '取消置顶'
PALETTE_REFERENCES_FLOOR = 10


# ---------------------------------------------------------------------------
# Source handling
# ---------------------------------------------------------------------------

STRING_OR_COMMENT = re.compile(r'"""[\s\S]*?"""|"(?:\\.|[^"\\])*"|//[^\n]*|/\*[\s\S]*?\*/')


def blank(match):
    return re.sub(r'[^\n]', ' ', match.group(0))


def mask_strings_and_comments(source):
    """Replace every comment and string literal with spaces so only code remains."""
    return STRING_OR_COMMENT.sub(blank, source)


def mask_comments(source):
    """Replace comments only; string literals stay searchable."""
    def replace(match):
        text = match.group(0)
        return text if text.startswith('"') else blank(match)
    return STRING_OR_COMMENT.sub(replace, source)


def brace_end(masked, opening, label, path):
    depth = 0
    for index in range(opening, len(masked)):
        char = masked[index]
        if char == '{':
            depth += 1
        elif char == '}':
            depth -= 1
            if depth == 0:
                return index + 1
    raise ValueError(f'{label}: unbalanced braces in {path}')


def paren_end(masked, opening, label, path):
    depth = 0
    for index in range(opening, len(masked)):
        char = masked[index]
        if char == '(':
            depth += 1
        elif char == ')':
            depth -= 1
            if depth == 0:
                return index + 1
    raise ValueError(f'{label}: unbalanced parentheses in {path}')


def block(masked, marker, label, path):
    """The `{ ... }` block that follows the single occurrence of `marker`."""
    count = masked.count(marker)
    if count != 1:
        raise ValueError(f'{label}: marker {marker!r} found {count} times in {path}, expected exactly 1')
    start = masked.index(marker)
    opening = masked.find('{', start)
    if opening < 0:
        raise ValueError(f'{label}: no opening brace after {marker!r} in {path}')
    return masked[start:brace_end(masked, opening, label, path)]


def require_present(masked, pattern, label, path):
    found = re.search(pattern, masked)
    if not found:
        raise ValueError(f'{label}: {path} is missing {pattern!r}')
    return found


def require_absent(masked, pattern, label, path):
    found = re.search(pattern, masked)
    if found:
        raise ValueError(f'{label}: {path} must not contain {found.group(0)!r}')


# ---------------------------------------------------------------------------
# Part 1: static invariants
# ---------------------------------------------------------------------------

SETTING_READ = ('floatingChatOrbEnabled = defaults.object(forKey: Key.floatingChatOrbEnabled) '
                'as? Bool ?? false')
SETTING_DECLARATION = re.compile(r'\bvar\s+floatingChatOrbEnabled\s*(?::\s*Bool)?\s*([={=])')


def check_setting_defaults_off(sources):
    label = 'floating chat orb off by default'
    masked = mask_strings_and_comments(sources[APP_SETTINGS])
    assignments = re.findall(r'(?<!let )\bfloatingChatOrbEnabled\s*=(?!=)', masked)
    if len(assignments) != 1:
        raise ValueError(f'{label}: expected exactly 1 assignment to floatingChatOrbEnabled in '
                         f'{APP_SETTINGS}, found {len(assignments)}')
    if masked.count(SETTING_READ) != 1:
        raise ValueError(f'{label}: the persisted read must be exactly {SETTING_READ!r} in {APP_SETTINGS}')
    declaration = SETTING_DECLARATION.search(masked)
    if not declaration:
        raise ValueError(f'{label}: missing "var floatingChatOrbEnabled: Bool" declaration in {APP_SETTINGS}')
    if declaration.group(1) != '{':
        # A stored property without a didSet observer: any inline default must be false.
        inline = re.match(r'=\s*(true|false)\b', masked[declaration.end() - 1:])
        if not inline or inline.group(1) != 'false':
            raise ValueError(f'{label}: floatingChatOrbEnabled carries an inline default other than false in '
                             f'{APP_SETTINGS}; the feature must stay off until the user turns it on')
    require_absent(masked, r'\bfloatingChatOrbEnabled\s*=\s*true\b', label, APP_SETTINGS)
    require_absent(masked, r'Key\.floatingChatOrbEnabled\s*\)\s*as\?\s*Bool\s*\?\?\s*true\b', label, APP_SETTINGS)
    if not re.search(r'static\s+let\s+floatingChatOrbEnabled\s*=\s*"floatingChatOrbEnabled"',
                     mask_comments(sources[APP_SETTINGS])):
        raise ValueError(f'{label}: Key.floatingChatOrbEnabled must stay "floatingChatOrbEnabled" so a stored '
                         f'value keeps its meaning')


def check_settings_section_order(sources):
    label = 'floating chat orb settings placement'
    masked = mask_strings_and_comments(sources[CONVERSATION_PAGE])
    positions = {}
    for marker in ('FloatingOrbSettingsSection()', 'QuickChatSettingsSection()'):
        count = masked.count(marker)
        if count != 1:
            raise ValueError(f'{label}: {marker!r} found {count} times in {CONVERSATION_PAGE}, expected exactly 1')
        positions[marker] = masked.index(marker)
    if positions['FloatingOrbSettingsSection()'] > positions['QuickChatSettingsSection()']:
        raise ValueError(f'{label}: FloatingOrbSettingsSection() must come before QuickChatSettingsSection() '
                         f'in {CONVERSATION_PAGE}')
    section = mask_strings_and_comments(sources[ORB_SETTINGS_SECTION])
    require_present(section, r'SettingsSwitch\s*\(\s*isOn:\s*\$settings\.floatingChatOrbEnabled\s*\)',
                    label, ORB_SETTINGS_SECTION)
    require_present(mask_comments(sources[ORB_SETTINGS_SECTION]), r'\bChromeSection\s*\(\s*title:\s*"',
                    label, ORB_SETTINGS_SECTION)


def catalog_zh_hans_unit(strings, key):
    entry = strings.get(key)
    localizations = entry.get('localizations') if isinstance(entry, dict) else None
    unit = localizations.get('zh-Hans', {}).get('stringUnit') if isinstance(localizations, dict) else None
    return unit if isinstance(unit, dict) else {}


def unescape_swift_literal(literal):
    simple = {'n': '\n', 't': '\t', 'r': '\r', '"': '"', "'": "'", '\\': '\\', '0': '\0'}
    out, index = [], 0
    while index < len(literal):
        char = literal[index]
        if char == '\\' and index + 1 < len(literal):
            nxt = literal[index + 1]
            out.append(simple.get(nxt, nxt))
            index += 2
        else:
            out.append(char)
            index += 1
    return ''.join(out)


def check_localizations(sources):
    label = 'floating chat orb zh-Hans strings'
    try:
        catalog = json.loads(sources[CATALOG])
    except ValueError as error:
        raise ValueError(f'{label}: {CATALOG} is not valid JSON: {error}')
    strings = catalog.get('strings') if isinstance(catalog, dict) else None
    if not isinstance(strings, dict):
        raise ValueError(f'{label}: {CATALOG} has no "strings" object')
    problems = []
    for key in REQUIRED_ORB_STRINGS:
        unit = catalog_zh_hans_unit(strings, key)
        value = unit.get('value')
        if not isinstance(value, str) or not value.strip():
            problems.append(f'key {key!r} has no zh-Hans stringUnit value')
        elif unit.get('state') != 'translated':
            problems.append(f'key {key!r} zh-Hans state is {unit.get("state")!r}, expected "translated"')
        elif value.strip() == key.strip():
            problems.append(f'key {key!r} zh-Hans is an untranslated copy of the English')
    unpin = catalog_zh_hans_unit(strings, 'Unpin').get('value')
    if unpin != REQUIRED_UNPIN_ZH_HANS:
        problems.append(f'"Unpin" zh-Hans is {unpin!r}, expected {REQUIRED_UNPIN_ZH_HANS!r}')
    section = mask_comments(sources[ORB_SETTINGS_SECTION])
    literals = re.findall(r'\b(?:title|detail):\s*"((?:\\.|[^"\\])*)"', section)
    if not literals:
        raise ValueError(f'{label}: found no title:/detail: string literals in {ORB_SETTINGS_SECTION}')
    for literal in literals:
        key = unescape_swift_literal(literal)
        unit = catalog_zh_hans_unit(strings, key)
        value = unit.get('value')
        if not isinstance(value, str) or not value.strip():
            problems.append(f'{ORB_SETTINGS_SECTION} shows {key!r}, which has no zh-Hans stringUnit value')
        elif unit.get('state') != 'translated':
            problems.append(f'{ORB_SETTINGS_SECTION} string {key!r} zh-Hans state is '
                            f'{unit.get("state")!r}, expected "translated"')
    if problems:
        raise ValueError(f'{label}: ' + '; '.join(problems))


CORE_CASES = ('.idle', '.working', '.unread', '.approval')


def check_orb_view(sources):
    label = 'FloatingOrbView palette, pre-baked mist GPU motion and badge invariants'
    masked = mask_strings_and_comments(sources[ORB_VIEW])
    motion_masked = mask_strings_and_comments(sources[ORB_MOTION_LAYER])
    mist_masked = mask_strings_and_comments(sources[ORB_MIST_ENGINE])
    for path, content in ((ORB_VIEW, masked), (ORB_MOTION_LAYER, motion_masked), (ORB_MIST_ENGINE, mist_masked)):
        for pattern in (r'ThemeManager\s*\.\s*spec\s*\.\s*accent\b', r'\bChrome\s*\.\s*accent\b'):
            require_absent(content, pattern, label, path)
        # Zero SwiftUI TimelineView in any orb state: pre-baked mist layers rotate purely via
        # WindowServer Core Animation with zero main-thread per-frame ticks.
        require_absent(content, r'\bTimelineView\b', f'{label} (zero TimelineView wakeups)', path)
    references = len(re.findall(r'\bFloatingOrbBrandPalette\s*\.', masked))
    if references < PALETTE_REFERENCES_FLOOR:
        raise ValueError(f'{label}: {ORB_VIEW} references FloatingOrbBrandPalette {references} times, '
                         f'fewer than the {PALETTE_REFERENCES_FLOOR} the brand hues need')

    # The badge is a sibling of the crystal shell inside the outer ZStack, never inside the clipped shell.
    body = block(masked, 'var body: some View {', label, ORB_VIEW)
    stack_marker = 'ZStack(alignment: badgeOnLeading ? .topLeading : .topTrailing) {'
    stack = block(body, stack_marker, label, ORB_VIEW)
    if stack.count('orbShell(') != 1:
        raise ValueError(f'{label}: expected exactly 1 orbShell( call inside the outer ZStack of {ORB_VIEW}')
    call_start = stack.index('orbShell(')
    call_end = paren_end(stack, call_start + len('orbShell'), label, ORB_VIEW)
    if 'statusBadge' in stack[call_start:call_end]:
        raise ValueError(f'{label}: statusBadge is mounted inside the orb shell of {ORB_VIEW}, where the '
                         f'circular clip shape cuts it off')
    after_shell = stack[call_end:]
    if after_shell.count('statusBadge(') != 1:
        raise ValueError(f'{label}: expected the badge once as a sibling after the orb shell in {ORB_VIEW}')
    badge_gate = block(after_shell, 'if state.showsBadge {', label, ORB_VIEW)
    require_present(badge_gate, r'\bstatusBadge\s*\(', label, ORB_VIEW)
    shell = block(masked, 'private func orbShell(', label, ORB_VIEW)
    require_absent(shell, r'\bstatusBadge\b', label, ORB_VIEW)
    # The crystal droplet avoids Glass.regular (.floatingGlass) frosting over dark wallpapers
    # and routes clear behind-window glass through ChromeMaterial (.chromeGlassEffect(.clear, ...)).
    require_absent(shell, r'\.floatingGlass\s*\(',
                   f'{label} (crystal orb must not wrap in Glass.regular .floatingGlass)', ORB_VIEW)
    require_absent(masked, r'\.glassEffect\s*\(',
                   f'{label} (raw .glassEffect must live in ChromeMaterial.swift)', ORB_VIEW)
    vessel = block(masked, 'private func vesselGround(', label, ORB_VIEW)
    require_present(vessel, r'\.chromeGlassEffect\s*\(\s*\.clear\s*,\s*in:\s*Circle\s*\(\s*\)\s*\)',
                    label, ORB_VIEW)
    require_absent(masked, r'\binnerRefractiveRing\b',
                   f'{label} (no 5pt inner compass ring around the crystal sphere)', ORB_VIEW)

    # Core state cases stay ordered and mount the pre-baked GPU motion layer.
    core = block(masked, 'private func opticalCore(', label, ORB_VIEW)
    positions = {}
    for case in CORE_CASES:
        marker = f'case {case}:'
        count = core.count(marker)
        if count != 1:
            raise ValueError(f'{label}: marker {marker!r} found {count} times in opticalCore of {ORB_VIEW}, '
                             f'expected exactly 1')
        positions[case] = core.index(marker)
    ordered = sorted(positions, key=positions.get)
    if ordered != list(CORE_CASES):
        raise ValueError(f'{label}: opticalCore case order in {ORB_VIEW} is {ordered}, expected {list(CORE_CASES)}')
    require_present(core, r'\bFloatingOrbMotionLayerView\s*\(', label, ORB_VIEW)

    # Pre-baked Plan A 3D optical engine invariants: bounded cache, smoothstep fBM,
    # unwarped 3D porcelain pearl nucleus, single-wall Fresnel crystal shell, meniscus cues, Gaussian softening.
    for pattern in (
        r'\bmaxCachedBuckets\b',
        r'\bsmoothFBM\s*\(',
        r'\bbakeBackVapor\s*\(',
        r'\bbakeFrontSilk\s*\(',
        r'\bbakeNucleus\s*\(',
        r'\bbakeCrystalShell\s*\(',
        r'\bbakeWorkingComet\s*\(',
        r'\bbakeApprovalGlow\s*\(',
        r'\bgaussianSoften\s*\(',
    ):
        require_present(mist_masked, pattern, label, ORB_MIST_ENGINE)

    # Core Animation motion layer invariants: self-sized, no redraw policy, pre-baked assets,
    # power/thermal/occlusion gates, clean pause teardown, and never gated on NSApp.isActive.
    for pattern in (
        r'\bfunc\s+sizeThatFits\s*\(',
        r'\blayerContentsRedrawPolicy\s*=\s*\.never\b',
        r'\bFloatingOrbMistEngine\s*\.\s*layers\s*\(',
        r'\bCABasicAnimation\s*\(',
        r'\bCAKeyframeAnimation\s*\(',
        r'\bCAAnimationGroup\s*\(',
        r'\bremoveAnimation\s*\(',
        r'\bremoveMistAnimations\s*\(',
        r'\bisLowPowerModeEnabled\b',
        r'\bthermalState\b',
    ):
        require_present(motion_masked, pattern, label, ORB_MOTION_LAYER)
    can_animate = block(motion_masked, 'private var canAnimateNow: Bool {', label, ORB_MOTION_LAYER)
    require_absent(can_animate, r'\bNSApp\s*\.\s*isActive\b',
                   f'{label} (background orb must animate while inactive)', ORB_MOTION_LAYER)
    sync_motion = block(motion_masked, 'private func syncMotionState(', label, ORB_MOTION_LAYER)
    if 'case .idle, .unread:' not in sync_motion:
        raise ValueError(f'{label}: syncMotionState in {ORB_MOTION_LAYER} must explicitly handle "case .idle, .unread:"')
    idle_start = sync_motion.index('case .idle, .unread:')
    working_start = sync_motion.index('case .working:')
    idle_branch = sync_motion[idle_start:working_start]
    require_present(idle_branch, r'\bremoveWorkingAnimations\s*\(', label, ORB_MOTION_LAYER)
    require_present(idle_branch, r'\bremoveApprovalAnimations\s*\(', label, ORB_MOTION_LAYER)
    require_present(idle_branch, r'\bapplyMistRestingFrame\s*\(', label, ORB_MOTION_LAYER)
    require_absent(idle_branch, r'\binstallWorkingAnimations\b|\binstallApprovalAnimations\b',
                   f'{label} (idle/unread must not run active working/approval ring cues)', ORB_MOTION_LAYER)


def check_pod_view(sources):
    label = 'FloatingOrbPodView top fade, trimmed header, full switcher and theme backdrop'
    masked = mask_strings_and_comments(sources[POD_VIEW])
    code_with_strings = mask_comments(sources[POD_VIEW])
    body_struct = block(masked, 'private struct FloatingOrbBoundThreadBody: View {', label, POD_VIEW)
    require_present(body_struct, r'\busesTimelineTopFade\s*:\s*false\b',
                    f'{label} (stacked pod header must not enable 72pt main-window top fade)', POD_VIEW)
    require_absent(body_struct, r'\busesTimelineTopFade\s*:\s*true\b', label, POD_VIEW)
    require_present(body_struct, r'\bFloatingOrbPodTopFadeMask\s*\(', label, POD_VIEW)

    # Pod header removes New Thread and Pin controls, exposes a scrollable full switcher, and uses distinct switch/open icons.
    header_code = block(code_with_strings, 'private struct FloatingOrbPodHeader: View {', label, POD_VIEW)
    for forbidden in (
        r'"plus\.bubble"',
        r'"pin(?:\.fill)?"',
        r'"arrow\.left\.arrow\.right"',
        r'"arrow\.up\.left\.and\.arrow\.down\.right"',
        r'\btogglePin\b',
        r'\bstartNewThread\b',
        r'\.prefix\s*\(\s*2\s*\)',
    ):
        require_absent(header_code, forbidden,
                       f'{label} (pod header must omit New Thread/Pin, avoid ambiguous arrow icons, and not cap switcher at 2)', POD_VIEW)
    require_present(header_code, r'"list\.bullet"', label, POD_VIEW)
    require_present(header_code, r'"arrow\.up\.forward\.app"', label, POD_VIEW)
    require_present(header_code, r'\bcontroller\s*\.\s*switchableThreads\b', label, POD_VIEW)
    require_present(header_code, r'\bscrolls\s*:\s*true\b', label, POD_VIEW)
    require_present(header_code, r'\bLazyVStack\s*\(', label, POD_VIEW)

    # Pod surface matches the main window's WindowBackdrop theme/transparency and keeps ComposerSurface elevated.
    require_absent(masked, r'\.floatingGlass\s*\(',
                   f'{label} (pod must match WindowBackdrop instead of washed 35% white .floatingGlass)', POD_VIEW)
    require_absent(masked, r'\.environment\s*\(\s*\\\.isOnGlassPanel\s*,\s*true\s*\)',
                   f'{label} (pod must not flatten ComposerSurface via isOnGlassPanel = true)', POD_VIEW)
    empty_body = block(masked, 'private struct FloatingOrbEmptyPodBody: View {', label, POD_VIEW)
    require_present(empty_body, r'\bComposerSurface\s*\(', label, POD_VIEW)
    backdrop = block(masked, 'private struct FloatingOrbPodBackdrop: View {', label, POD_VIEW)
    for token in (r'\bWindowBackdrop\s*\.\s*scrim\s*\(', r'\bWindowBackdrop\s*\.\s*wallpaperVeil\s*\(',
                  r'\bWindowBackdrop\s*\.\s*textureWallpaperOpacity\s*\(', r'\bBehindWindowBlur\s*\('):
        require_present(backdrop, token, label, POD_VIEW)
    # Borderless transparent FloatingOrbPodPanel relies on FloatingOrbPodBackdrop staying hit-testable
    # so Liquid Glass / translucent pixels stay in WindowServer's event shape (matching WindowBackdrop).
    # Disabling hit-testing on the backdrop lets wheel/trackpad scroll events over prose fall straight
    # through to windows behind the pod, while the exterior shadow mask outside the pod must stay click-through.
    require_absent(backdrop, r'\.allowsHitTesting\s*\(\s*false\s*\)',
                   f'{label} (FloatingOrbPodBackdrop must stay hit-testable so transparent pod glass receives wheel/trackpad events)', POD_VIEW)
    surface = block(masked, 'private struct FloatingOrbPodSurface: ViewModifier {', label, POD_VIEW)
    require_present(surface, r'\bFloatingOrbPodExteriorShadowMask\b[\s\S]*?\.allowsHitTesting\s*\(\s*false\s*\)',
                    f'{label} (exterior shadow mask must stay non-hit-testable so outer shadow padding stays click-through)', POD_VIEW)


REQUIRED_PANEL_TOKENS = (
    (r'\.nonactivatingPanel\b', '.nonactivatingPanel (the panel never activates the app)'),
    (r'\bhidesOnDeactivate\s*=\s*false\b', 'hidesOnDeactivate = false'),
    (r'\bcanHide\s*=\s*false\b', 'canHide = false'),
    (r'\.canJoinAllApplications\b', '.canJoinAllApplications'),
    (r'\.fullScreenAuxiliary\b', '.fullScreenAuxiliary'),
)
BEHAVIOR_CONFLICTS = (('stationary', 'transient'), ('canJoinAllSpaces', 'moveToActiveSpace'))
ENUM_CASE = re.compile(r'\.[A-Za-z_][A-Za-z0-9_]*')
POD_PANEL_DECLARATION = re.compile(r'\bclass\s+FloatingOrbPodPanel\s*(:[^{]*)?\{')
CONTENT_VIEW_UNLOAD = re.compile(r'\bcontentView\s*=\s*nil\b')
PANEL_HIDE = re.compile(r'\borderOut\s*\(|\bsetIsVisible\s*\(\s*false\s*\)|\bisVisible\s*=\s*false\b')
ASYNC_DISPATCH = re.compile(
    r'DispatchQueue\.[A-Za-z_.]*(?:\([^()]*\))?\.(?:async|asyncAfter)\s*[{(]'
    r'|\bTask(?:\.detached)?\s*(?:<[^<>{}]*>)?\s*(?:\((?:[^()]|\([^()]*\))*\))?\s*\{'
    r'|\bMainActor\.run\s*\{'
    r'|\bTimer\.scheduledTimer\s*\('
    r'|\bNSAnimationContext\.runAnimationGroup\s*\('
    r'|\bRunLoop\.main\.perform\s*\{'
    r'|\bcompletion:\s*\{'
    r'|\bsetCompletionBlock\s*\{'
)
BEHAVIOR_TOKENS = frozenset({'stationary', 'transient', 'canJoinAllSpaces', 'moveToActiveSpace',
                             'canJoinAllApplications', 'fullScreenAuxiliary'})


def bracket_end(masked, opening):
    depth = 0
    for index in range(opening, len(masked)):
        char = masked[index]
        if char == '[':
            depth += 1
        elif char == ']':
            depth -= 1
            if depth == 0:
                return index + 1
    return -1


def enum_array_literals(masked):
    """Every `[.a, .b]` literal in masked Swift whose members are all enum cases."""
    for match in re.finditer(r'\[', masked):
        opening = match.start()
        end = bracket_end(masked, opening)
        if end < 0:
            continue
        tokens = [token for token in re.split(r'[\s,]+', masked[opening + 1:end - 1].strip()) if token]
        if tokens and all(ENUM_CASE.fullmatch(token) for token in tokens):
            yield tokens


def async_block_ranges(masked):
    """Source ranges of closures dispatched to a later run-loop turn."""
    for match in ASYNC_DISPATCH.finditer(masked):
        try:
            if match.group(0).rstrip().endswith('{'):
                opening = match.end() - 1
            else:
                close = paren_end(masked, match.end() - 1, 'async dispatch', 'panel sources')
                inner = masked.rfind('{', match.end() - 1, close)
                if inner >= 0:
                    opening = inner  # async(execute: { ... }) style
                else:
                    brace = masked.find('{', close)
                    if brace < 0 or masked[close:brace].strip():
                        continue
                    opening = brace  # trailing closure after the call
            yield match.start(), brace_end(masked, opening, 'async dispatch', 'panel sources')
        except ValueError:
            continue


def check_panels_and_controller(sources):
    label = 'floating orb panels and controller'
    masked = {path: mask_strings_and_comments(sources[path]) for path in PANEL_FILES}
    for pattern, description in REQUIRED_PANEL_TOKENS:
        if not any(re.search(pattern, masked[path]) for path in PANEL_FILES):
            raise ValueError(f'{label}: {description} not found in any of {", ".join(PANEL_FILES)}')
    literals = {path: list(enum_array_literals(masked[path])) for path in PANEL_FILES}
    if not any(any(token[1:] in BEHAVIOR_TOKENS for token in tokens)
               for path in PANEL_FILES for tokens in literals[path]):
        raise ValueError(f'{label}: no enum-case array literal carrying a collectionBehavior flag in '
                         f'{", ".join(PANEL_FILES)}; the collectionBehavior flags moved, update the check')
    for path in PANEL_FILES:
        for tokens in literals[path]:
            names = {token[1:] for token in tokens}
            for left, right in BEHAVIOR_CONFLICTS:
                if left in names and right in names:
                    raise ValueError(f'{label}: {path} mixes .{left} and .{right} in one collectionBehavior '
                                     f'literal [{" ".join(tokens)}]')
    combined = '\n'.join(masked[path] for path in PANEL_FILES)
    declarations = list(POD_PANEL_DECLARATION.finditer(combined))
    if len(declarations) != 1:
        raise ValueError(f'{label}: expected exactly 1 "class FloatingOrbPodPanel" across '
                         f'{", ".join(PANEL_FILES)}, found {len(declarations)}')
    bases = [base.strip() for base in (declarations[0].group(1) or '').lstrip(':').split(',') if base.strip()]
    if 'DCDisplayCycleGuardedPanel' not in bases:
        raise ValueError(f'{label}: FloatingOrbPodPanel must inherit DCDisplayCycleGuardedPanel '
                         f'(found bases {bases})')
    unloaded = []
    for path in PANEL_FILES:
        text = masked[path]
        ranges = list(async_block_ranges(text))
        for assignment in CONTENT_VIEW_UNLOAD.finditer(text):
            if any(start < assignment.start() < end for start, end in ranges):
                unloaded.append(path)
    if not unloaded:
        raise ValueError(f'{label}: no "contentView = nil" inside an async dispatch (DispatchQueue.main.async, '
                         f'asyncAfter, Task, Timer) in {", ".join(PANEL_FILES)}; a collapsed pod must unload its '
                         f'content view on a later run-loop turn')
    if not any(PANEL_HIDE.search(masked[path]) for path in unloaded):
        raise ValueError(f'{label}: the file unloading the pod content view does not hide the panel '
                         f'(orderOut / setIsVisible(false))')

    # Resident performance invariants: narrow hover tracking rect (no .inVisibleRect),
    # Low Power Mode / thermal / pod-visible animation pauses, and deferred hidden thread scans.
    host_view = block(masked[PANELS], 'final class FloatingOrbInteractiveHostView: NSView {', label, PANELS)
    require_present(host_view, r'\brefreshTrackingArea\s*\(', label, PANELS)
    require_absent(host_view, r'\.inVisibleRect\b',
                   f'{label} (hover tracking must stay scoped to the orb hit rect)', PANELS)
    controller_masked = masked[CONTROLLER]
    for pattern in (
        r'\bNSProcessInfoPowerStateDidChange\b',
        r'\bthermalStateDidChangeNotification\b',
        r'\bisLowPowerModeEnabled\b',
        r'\bisThermalThrottled\b',
        r'\bneedsThreadStateRefresh\b',
    ):
        require_present(controller_masked, pattern, label, CONTROLLER)
    pause_prop = block(controller_masked, 'var isOrbAnimationPaused: Bool {', label, CONTROLLER)
    for token in (r'\bisPodVisible\b', r'\bisLowPowerModeEnabled\b', r'\bisThermalThrottled\b'):
        require_present(pause_prop, token, label, CONTROLLER)
    require_present(controller_masked, r'\bfunc\s+captureBoundDraftBeforeDiscard\s*\(', label, CONTROLLER)
    observe_fn = block(controller_masked, 'private func observeModel(', label, CONTROLLER)
    require_present(observe_fn, r'\bmodel\s*\.\s*selectedThreadID\b',
                    f'{label} (pod must track main-window selectedThreadID)', CONTROLLER)
    require_present(controller_masked, r'\bvar\s+switchableThreads\b', label, CONTROLLER)
    require_present(controller_masked, r'\bdeferredMainSelectedThreadID\b', label, CONTROLLER)
    draft_guard = block(controller_masked, 'private func hasBlockingPodDraft(', label, CONTROLLER)
    require_present(draft_guard, r'\bhasUnsentEmptyDraft\b',
                    f'{label} (empty pod unsent draft must block main-window selection override)', CONTROLLER)
    require_absent(controller_masked, r'\bswitchableThreadsCap\b',
                   f'{label} (switcher must expose all eligible threads without arbitrary cap)', CONTROLLER)
    for retired in (r'\bisPodPinned\b', r'\btogglePin\b', r'\bstartNewThread\b'):
        require_absent(controller_masked, retired, f'{label} (retired pod controls removed)', CONTROLLER)
    app_model_masked = mask_strings_and_comments(sources[APP_MODEL])
    discard_fn = block(app_model_masked, 'private func discardThreadState(', label, APP_MODEL)
    require_present(discard_fn, r'\bcaptureBoundDraftBeforeDiscard\s*\(', label, APP_MODEL)


def check_app_delegate_reopen(sources):
    label = 'applicationShouldHandleReopen shows the main window'
    handler = block(mask_strings_and_comments(sources[APP_DELEGATE]),
                    'func applicationShouldHandleReopen(', label, APP_DELEGATE)
    require_present(handler, r'\bisMainVisible\b', f'{label} (the orb panel alone makes hasVisibleWindows true '
                    f'while the main window is closed)', APP_DELEGATE)
    require_present(handler, r'\bshowMain\s*\(', label, APP_DELEGATE)


def check_guarded_panel(sources):
    label = 'DCDisplayCycleGuardedPanel'
    header = mask_comments(sources[GUARDED_WINDOW_H])
    if len(re.findall(r'@interface\s+DCDisplayCycleGuardedPanel\s*:\s*NSPanel\b', header)) != 1:
        raise ValueError(f'{label}: {GUARDED_WINDOW_H} must declare exactly one '
                         f'"@interface DCDisplayCycleGuardedPanel : NSPanel"')
    implementation = mask_comments(sources[GUARDED_WINDOW_M])
    if len(re.findall(r'@implementation\s+DCDisplayCycleGuardedPanel\b', implementation)) != 1:
        raise ValueError(f'{label}: {GUARDED_WINDOW_M} must contain exactly one '
                         f'"@implementation DCDisplayCycleGuardedPanel"')
    if implementation.count('_postWindowNeedsUpdateConstraints') < 2:
        raise ValueError(f'{label}: {GUARDED_WINDOW_M} must still override _postWindowNeedsUpdateConstraints '
                         f'in both guarded window classes')


STATIC_CHECKS = (
    ('setting_defaults_off', check_setting_defaults_off),
    ('settings_section_order', check_settings_section_order),
    ('localizations', check_localizations),
    ('orb_view', check_orb_view),
    ('pod_view', check_pod_view),
    ('panels_and_controller', check_panels_and_controller),
    ('app_delegate_reopen', check_app_delegate_reopen),
    ('guarded_panel', check_guarded_panel),
)

# ---------------------------------------------------------------------------
# Part 2: swiftc behavior fixture
# ---------------------------------------------------------------------------

MAIN_SWIFT = r'''import AppKit
import CoreGraphics
import Darwin
import Foundation
import SwiftUI

/// Stand-in for the app's `Color(hex:)` (Tivano/UI/Theme/AppTheme.swift), which is not compiled here.
extension Color {
    init(hex: String) {
        var digits = Substring(hex.trimmingCharacters(in: .whitespacesAndNewlines))
        if digits.hasPrefix("#") {
            digits = digits.dropFirst()
        } else if digits.hasPrefix("0x") || digits.hasPrefix("0X") {
            digits = digits.dropFirst(2)
        }
        let value = UInt32(digits, radix: 16) ?? 0
        self.init(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255,
            opacity: 1
        )
    }
}

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

enum Check {
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw CheckFailure(message) }
    }

    static func near(_ lhs: CGFloat, _ rhs: CGFloat, tolerance: CGFloat = 1e-6) -> Bool {
        abs(lhs - rhs) <= tolerance
    }

    static func rect(_ frame: CGRect) -> String {
        "(\(frame.minX), \(frame.minY), \(frame.width) x \(frame.height))"
    }

    static func sameRect(_ actual: CGRect, _ expected: CGRect, _ label: String) throws {
        try require(
            near(actual.minX, expected.minX) && near(actual.minY, expected.minY)
                && near(actual.width, expected.width) && near(actual.height, expected.height),
            "\(label): got \(rect(actual)), expected \(rect(expected))"
        )
    }

    static func samePoint(_ actual: CGPoint, _ expected: CGPoint, _ label: String) throws {
        try require(near(actual.x, expected.x) && near(actual.y, expected.y),
                    "\(label): got (\(actual.x), \(actual.y)), expected (\(expected.x), \(expected.y))")
    }

    static func inside(_ inner: CGRect, _ outer: CGRect, _ label: String) throws {
        try require(
            inner.minX >= outer.minX - 1e-6 && inner.minY >= outer.minY - 1e-6
                && inner.maxX <= outer.maxX + 1e-6 && inner.maxY <= outer.maxY + 1e-6,
            "\(label): \(rect(inner)) leaves \(rect(outer))"
        )
    }
}

// MARK: - Visual state and brand palette

@MainActor
func testVisualStateAndPalette() throws {
    try Check.require(FloatingOrbVisualState.allCases.count == 4, "the orb has four visual states")
    try Check.require(!FloatingOrbVisualState.idle.showsBadge && !FloatingOrbVisualState.working.showsBadge,
                      "idle and working show no badge")
    try Check.require(FloatingOrbVisualState.unread.showsBadge && FloatingOrbVisualState.approval.showsBadge,
                      "unread and approval show the badge")
    try Check.require(!FloatingOrbVisualState.idle.usesTimeline && !FloatingOrbVisualState.unread.usesTimeline,
                      "idle and unread never animate over time")
    try Check.require(FloatingOrbVisualState.working.usesTimeline && FloatingOrbVisualState.approval.usesTimeline,
                      "working and approval animate")

    try Check.require(FloatingOrbBrandPalette.azureLight().count == 9 && FloatingOrbBrandPalette.azureDark().count == 9,
                      "the azure 3x3 meshes carry 9 nodes each")
    try Check.require(FloatingOrbBrandPalette.creationClay().count == 9, "the creation 3x3 mesh carries 9 nodes")
    try Check.require(FloatingOrbBrandPalette.approvalMesh(isDark: false).count == 9
                      && FloatingOrbBrandPalette.approvalMesh(isDark: true).count == 9,
                      "the approval 3x3 meshes carry 9 nodes each")
    try Check.require(FloatingOrbBrandPalette.primaryTint(isDark: false, isCreation: false) == FloatingOrbBrandPalette.azureMid,
                      "the light primary tint is the azure mid glaze")
    try Check.require(FloatingOrbBrandPalette.primaryTint(isDark: true, isCreation: false) == FloatingOrbBrandPalette.darkPrimary,
                      "the dark primary tint is the dark azure")
    try Check.require(FloatingOrbBrandPalette.primaryTint(isDark: false, isCreation: true) == FloatingOrbBrandPalette.clay
                      && FloatingOrbBrandPalette.primaryTint(isDark: true, isCreation: true) == FloatingOrbBrandPalette.clay,
                      "the creation primary tint is the coral clay")
    try Check.require(FloatingOrbBrandPalette.glint(isCreation: false) == FloatingOrbBrandPalette.highlight
                      && FloatingOrbBrandPalette.glint(isCreation: true) == FloatingOrbBrandPalette.clayHighlight,
                      "the glint follows the appearance")
    try Check.require(FloatingOrbBrandPalette.approvalTint(isDark: false) == FloatingOrbBrandPalette.approvalAmber
                      && FloatingOrbBrandPalette.approvalTint(isDark: true) == FloatingOrbBrandPalette.approvalAmberDark,
                      "the approval tint is warm amber")

    func srgb(_ color: Color, _ label: String) throws -> (red: Double, green: Double, blue: Double) {
        guard let resolved = NSColor(color).usingColorSpace(.sRGB) else {
            throw CheckFailure("\(label): could not resolve the brand color to sRGB")
        }
        return (Double(resolved.redComponent), Double(resolved.greenComponent), Double(resolved.blueComponent))
    }
    let light = try srgb(FloatingOrbBrandPalette.primaryTint(isDark: false, isCreation: false), "light primary tint")
    try Check.require(light.blue > light.red && light.blue > light.green,
                      "the light primary tint is azure, not green: \(light)")
    let dark = try srgb(FloatingOrbBrandPalette.primaryTint(isDark: true, isCreation: false), "dark primary tint")
    try Check.require(dark.blue > dark.red && dark.blue > dark.green,
                      "the dark primary tint is azure, not green: \(dark)")
    let clay = try srgb(FloatingOrbBrandPalette.clay, "creation clay")
    try Check.require(clay.red > clay.green && clay.green > clay.blue, "the creation clay is warm coral: \(clay)")
    let amber = try srgb(FloatingOrbBrandPalette.approvalTint(isDark: false), "approval amber")
    try Check.require(amber.red > amber.blue && amber.green > amber.blue, "the approval tint is amber: \(amber)")
    print("PASS visual state and brand palette: badge/timeline flags, 9-node meshes, azure (not green) brand tint, amber approval")
}

// MARK: - FloatingOrbVisibilityPolicy.evaluate

func orbInput(
    isEnabled: Bool = true,
    filePicker: Bool = false,
    appActive: Bool = false,
    visible: Bool = true,
    miniaturized: Bool = false,
    onActiveSpace: Bool = true,
    occluded: Bool = false,
    stageManager: Bool = false,
    fullScale: Bool = true,
    covered: Bool = false
) -> FloatingOrbVisibilityInput {
    FloatingOrbVisibilityInput(
        isEnabled: isEnabled,
        isFilePickerExempt: filePicker,
        appIsActive: appActive,
        mainWindowVisible: visible,
        mainWindowMiniaturized: miniaturized,
        mainWindowOnActiveSpace: onActiveSpace,
        mainWindowOccluded: occluded,
        stageManagerEnabled: stageManager,
        mainWindowFullScaleOnStage: fullScale,
        mainWindowCoveredByFrontApp: covered
    )
}

func testVisibilityPolicy() throws {
    let scenarios: [(name: String, input: FloatingOrbVisibilityInput, expected: FloatingOrbVisibilityDecision)] = [
        ("feature off hides, even in the background", orbInput(isEnabled: false), .hidden),
        ("feature off hides even with the file-picker exemption", orbInput(isEnabled: false, filePicker: true), .hidden),
        ("foreground with the main window visible hides",
         orbInput(appActive: true, visible: true, miniaturized: false, onActiveSpace: true), .hidden),
        ("foreground with the main window closed (Cmd+W) shows",
         orbInput(appActive: true, visible: false, onActiveSpace: false), .visible),
        ("foreground with the main window minimized shows",
         orbInput(appActive: true, visible: true, miniaturized: true), .visible),
        ("foreground with the main window on another Space shows",
         orbInput(appActive: true, visible: true, onActiveSpace: false), .visible),
        ("background on a regular desktop (Stage Manager off) shows",
         orbInput(appActive: false, stageManager: false), .visible),
        ("background Stage Manager left-strip thumbnail (scale < 0.85) shows",
         orbInput(appActive: false, visible: true, miniaturized: false, onActiveSpace: true, occluded: false,
                  stageManager: true, fullScale: false, covered: false), .visible),
        ("background Stage Manager auto-hidden strip off the negative-X edge shows",
         orbInput(appActive: false, visible: true, miniaturized: false, onActiveSpace: true, occluded: true,
                  stageManager: true, fullScale: false), .visible),
        ("background Stage Manager auto-hidden strip before occlusion catches up shows",
         orbInput(appActive: false, visible: true, miniaturized: false, onActiveSpace: true, occluded: false,
                  stageManager: true, fullScale: false), .visible),
        ("background Stage Manager full-size side by side in the same group, unobstructed, hides",
         orbInput(appActive: false, visible: true, miniaturized: false, onActiveSpace: true, occluded: false,
                  stageManager: true, fullScale: true, covered: false), .hidden),
        ("background Stage Manager full-size but covered (>= 35%) shows",
         orbInput(appActive: false, visible: true, miniaturized: false, onActiveSpace: true, occluded: false,
                  stageManager: true, fullScale: true, covered: true), .visible),
        ("background Stage Manager full-size but occluded shows",
         orbInput(appActive: false, occluded: true, stageManager: true, fullScale: true), .visible),
        ("background Stage Manager with the main window minimized shows",
         orbInput(appActive: false, miniaturized: true, stageManager: true), .visible),
        ("background Stage Manager with the main window on another Space shows",
         orbInput(appActive: false, onActiveSpace: false, stageManager: true), .visible),
        ("background with the main window closed shows",
         orbInput(appActive: false, visible: false, onActiveSpace: false, occluded: true), .visible),
        ("NSOpenPanel exemption shows over the foreground main window",
         orbInput(filePicker: true, appActive: true, visible: true, miniaturized: false, onActiveSpace: true), .visible),
    ]
    for scenario in scenarios {
        let actual = FloatingOrbVisibilityPolicy.evaluate(scenario.input)
        try Check.require(actual == scenario.expected,
                          "evaluate: \(scenario.name): got \(actual), expected \(scenario.expected)")
    }
    print("PASS evaluate: \(scenarios.count) scenarios (off, foreground visible/closed/minimized/other Space, "
          + "background desktop, Stage Manager thumbnail/auto-hidden/side-by-side/covered/occluded/minimized, NSOpenPanel exemption)")

    // Negative controls: each signal the policy reads must be able to flip the decision, or the scenarios above prove nothing.
    let thumbnail = orbInput(stageManager: true, fullScale: false)
    var ignoringScale = thumbnail
    ignoringScale.mainWindowFullScaleOnStage = true
    try Check.require(FloatingOrbVisibilityPolicy.evaluate(thumbnail) == .visible,
                      "negative control: the left-strip thumbnail scenario must show")
    try Check.require(FloatingOrbVisibilityPolicy.evaluate(ignoringScale) == .hidden,
                      "negative control: ignoring the thumbnail scale misjudges the orb as hidden, so a probe that "
                      + "always reported full scale would break the thumbnail scenario")

    let covered = orbInput(stageManager: true, fullScale: true, covered: true)
    var ignoringCoverage = covered
    ignoringCoverage.mainWindowCoveredByFrontApp = false
    try Check.require(FloatingOrbVisibilityPolicy.evaluate(covered) == .visible,
                      "negative control: the covered scenario must show")
    try Check.require(FloatingOrbVisibilityPolicy.evaluate(ignoringCoverage) == .hidden,
                      "negative control: ignoring coverage misjudges the orb as hidden")

    let minimized = orbInput(appActive: true, visible: true, miniaturized: true)
    var ignoringMiniaturized = minimized
    ignoringMiniaturized.mainWindowMiniaturized = false
    try Check.require(FloatingOrbVisibilityPolicy.evaluate(ignoringMiniaturized) == .hidden,
                      "negative control: ignoring miniaturization misjudges the orb as hidden")

    let exempt = orbInput(filePicker: true, appActive: true, visible: true, miniaturized: false, onActiveSpace: true)
    var ignoringExemption = exempt
    ignoringExemption.isFilePickerExempt = false
    try Check.require(FloatingOrbVisibilityPolicy.evaluate(ignoringExemption) == .hidden,
                      "negative control: ignoring the file-picker exemption misjudges the orb as hidden")

    let closed = orbInput(appActive: true, visible: false)
    var ignoringClosed = closed
    ignoringClosed.mainWindowVisible = true
    ignoringClosed.mainWindowOnActiveSpace = true
    try Check.require(FloatingOrbVisibilityPolicy.evaluate(ignoringClosed) == .hidden,
                      "negative control: ignoring a closed main window misjudges the orb as hidden")
    print("PASS evaluate negative controls: scale, coverage, miniaturization, exemption and closure each flip the decision")
}

// MARK: - FloatingOrbVisibilityPolicy.isFullScaleOnStage

func testFullScaleOnStage() throws {
    let screens = [CGRect(x: 0, y: 0, width: 1440, height: 900), CGRect(x: 1440, y: 0, width: 1920, height: 1080)]
    let appKit = CGRect(x: 100, y: 100, width: 1200, height: 800)
    let fullScale: (CGRect?, CGFloat) -> Bool = { bounds, threshold in
        FloatingOrbVisibilityPolicy.isFullScaleOnStage(
            appKitFrame: appKit, serverBounds: bounds, screenCGFrames: screens, scaleThreshold: threshold
        )
    }
    try Check.require(fullScale(CGRect(x: 100, y: 100, width: 1200, height: 800), 0.85), "full-size bounds are full scale")
    try Check.require(fullScale(CGRect(x: 92, y: 96, width: 1216, height: 812), 0.85),
                      "WindowServer bounds slightly larger than the AppKit frame are full scale")
    try Check.require(fullScale(CGRect(x: 100, y: 100, width: 1020, height: 680), 0.85),
                      "exactly the 0.85 scale is full scale")
    try Check.require(!fullScale(CGRect(x: 100, y: 100, width: 1019, height: 680), 0.85),
                      "one point under the 0.85 scale is not full scale")
    try Check.require(!fullScale(CGRect(x: 100, y: 100, width: 300, height: 200), 0.85),
                      "a Stage Manager thumbnail (0.25 scale) is not full scale")
    try Check.require(!fullScale(nil, 0.85), "missing WindowServer bounds are not full scale")
    try Check.require(!fullScale(CGRect(x: -1300, y: 100, width: 1200, height: 800), 0.85),
                      "auto-hidden bounds off the negative-X edge are not full scale (no screen intersection)")
    try Check.require(!fullScale(.zero, 0.85) && !fullScale(.null, 0.85), "empty or null bounds are not full scale")
    try Check.require(!fullScale(CGRect(x: 100, y: 100, width: CGFloat.nan, height: 800), 0.85),
                      "NaN bounds are not full scale")
    try Check.require(!FloatingOrbVisibilityPolicy.isFullScaleOnStage(
        appKitFrame: .null, serverBounds: appKit, screenCGFrames: screens), "a null AppKit frame is not full scale")
    try Check.require(!FloatingOrbVisibilityPolicy.isFullScaleOnStage(
        appKitFrame: appKit, serverBounds: appKit, screenCGFrames: []), "no screens means not full scale")
    try Check.require(fullScale(CGRect(x: 1500, y: 0, width: 1200, height: 800), 0.85),
                      "bounds on the second display are full scale")
    try Check.require(fullScale(CGRect(x: 100, y: 100, width: 700, height: 500), 0.5),
                      "a custom 0.5 threshold accepts a 0.58 scale")
    try Check.require(!fullScale(CGRect(x: 100, y: 100, width: 700, height: 500), 0.85),
                      "the default threshold rejects a 0.58 scale")
    print("PASS isFullScaleOnStage: 0.85 threshold, thumbnails, off-screen, nil/NaN/empty, multi-display, custom threshold")
}

// MARK: - FloatingOrbVisibilityPolicy.isSubstantiallyCovered

func testSubstantialCoverage() throws {
    let window = CGRect(x: 0, y: 0, width: 400, height: 400)
    let covered: ([CGRect], CGFloat, CGRect) -> Bool = { rects, threshold, frame in
        FloatingOrbVisibilityPolicy.isSubstantiallyCovered(mainWindowCGRect: frame, coveringRects: rects, threshold: threshold)
    }
    // What a double-counting implementation would compute: the summed clipped areas.
    let naiveFraction: ([CGRect]) -> CGFloat = { rects in
        let sum = rects.reduce(CGFloat(0)) { total, rect in
            let hit = rect.intersection(window)
            return total + (hit.isNull || hit.isEmpty ? 0 : hit.width * hit.height)
        }
        return min(sum / (window.width * window.height), 1)
    }
    let quarter = CGRect(x: 0, y: 0, width: 200, height: 200)
    let top = CGRect(x: 0, y: 0, width: 400, height: 100)
    let notch = CGRect(x: 0, y: 0, width: 100, height: 200)
    let bottom = CGRect(x: 0, y: 300, width: 400, height: 100)

    try Check.require(!covered([], 0.35, window), "no covering windows")
    try Check.require(!covered([.null, .zero, CGRect(x: 10, y: 10, width: 0, height: 50)], 0.35, window),
                      "empty covering windows are ignored")
    try Check.require(!covered([quarter], 0.35, window), "a quarter is under 35%")
    try Check.require(!covered([quarter, quarter], 0.35, window),
                      "two identical quarter covers union to 25% (< 35%); they must not double-count to 50%")
    try Check.require(!covered([quarter, quarter, quarter], 0.35, window), "three identical quarter covers union to 25%")
    try Check.require(naiveFraction([quarter, quarter]) >= 0.35,
                      "negative control: a naive sum would misjudge two identical quarters as 50% covered")
    try Check.require(!covered([top, notch], 0.35, window),
                      "partially overlapping covers union to 31.25% (25% + 12.5% - 6.25%), under 35%")
    try Check.require(naiveFraction([top, notch]) >= 0.35,
                      "negative control: a naive sum would misjudge the L-shaped overlap as 37.5% covered")
    try Check.require(covered([top, notch, bottom], 0.35, window), "31.25% plus a 25% strip is 56.25%, covered")
    try Check.require(covered([CGRect(x: 0, y: 0, width: 400, height: 140)], 0.35, window), "exactly 35% meets the threshold")
    try Check.require(!covered([CGRect(x: 0, y: 0, width: 400, height: 139)], 0.35, window), "34.75% is under 35%")
    try Check.require(!covered([CGRect(x: -500, y: -500, width: 700, height: 700)], 0.35, window),
                      "covers are clipped to the window (a 25% overlap)")
    try Check.require(covered([CGRect(x: -500, y: -500, width: 1400, height: 1400)], 0.35, window),
                      "a cover larger than the window is capped at 100%")
    let third = CGRect(x: 0, y: 0, width: 140, height: 400)
    try Check.require(covered([third, third.offsetBy(dx: 260, dy: 0)], 0.35, window),
                      "two disjoint 35% strips cover 70%")
    let column = CGRect(x: 100, y: 0, width: 100, height: 400)
    try Check.require(covered([column, column.offsetBy(dx: 100, dy: 0), column.offsetBy(dx: -100, dy: 0)], 0.35, window),
                      "three adjacent quarters cover 75%")
    try Check.require(covered([quarter], 0.2, window), "a custom 0.2 threshold accepts 25%")
    try Check.require(!covered([quarter], 0.3, window), "a custom 0.3 threshold rejects 25%")
    try Check.require(!covered([window], 0.35, .null), "a null window is never covered")
    try Check.require(!covered([window], 0.35, CGRect(x: 0, y: 0, width: 0, height: 400)), "an empty window is never covered")
    try Check.require(!covered([CGRect(x: 0, y: 0, width: CGFloat.nan, height: 100)], 0.35, window),
                      "NaN covers are ignored")
    print("PASS isSubstantiallyCovered: exact union area (overlaps never double-count), 35% threshold, clipping, custom threshold")
}

// MARK: - FloatingOrbThreadSelector

func testThreadSelector() throws {
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    var labels: [UUID: String] = [:]
    func id(_ name: String) -> UUID {
        let number = Int(name.unicodeScalars.first!.value) * 1000 + name.count
        return UUID(uuidString: String(format: "00000000-0000-0000-0000-%012ld", number))!
    }
    func candidate(_ name: String, attention: Bool = false, unread: Bool = false, running: Bool = false,
                   at seconds: TimeInterval) -> FloatingOrbThreadCandidate {
        let made = FloatingOrbThreadCandidate(id: id(name), needsAttention: attention, hasUnread: unread,
                                              isRunning: running, updatedAt: base.addingTimeInterval(seconds))
        labels[made.id] = name
        return made
    }
    func describe(_ value: UUID?) -> String { value.flatMap { labels[$0] } ?? "nil" }
    func describe(_ values: [UUID]) -> String { "[" + values.map { labels[$0] ?? "?" }.joined(separator: ", ") + "]" }
    func target(_ candidates: [FloatingOrbThreadCandidate], _ bound: String?) -> UUID? {
        FloatingOrbThreadSelector.targetThreadID(candidates: candidates, boundThreadID: bound.map(id))
    }
    func quick(_ candidates: [FloatingOrbThreadCandidate], _ bound: String?) -> [UUID] {
        FloatingOrbThreadSelector.quickSwitchIDs(candidates: candidates, boundThreadID: bound.map(id))
    }
    func expect(_ actual: UUID?, _ expected: String?, _ message: String) throws {
        let expectedText = expected ?? "nil"
        try Check.require(actual == expected.map(id), "\(message): got \(describe(actual)), expected \(expectedText)")
    }
    func expect(_ actual: [UUID], _ expected: [String], _ message: String) throws {
        try Check.require(actual == expected.map(id), "\(message): got \(describe(actual)), expected \(expected)")
        try Check.require(actual.count <= 2, "\(message): more than two quick-switch sessions")
        try Check.require(Set(actual).count == actual.count, "\(message): duplicate quick-switch sessions")
    }

    let approval = candidate("P", attention: true, at: 10)
    let unread = candidate("U", unread: true, at: 20)
    let running = candidate("R", running: true, at: 30)
    let idle = candidate("I", at: 5)

    // Aggregate state priority: approval > unread > working > idle.
    try Check.require(FloatingOrbThreadSelector.aggregateState(candidates: []) == .idle, "no sessions: idle")
    try Check.require(FloatingOrbThreadSelector.aggregateState(candidates: [idle]) == .idle, "an idle session: idle")
    try Check.require(FloatingOrbThreadSelector.aggregateState(candidates: [idle, running]) == .working, "a running session: working")
    try Check.require(FloatingOrbThreadSelector.aggregateState(candidates: [running, unread]) == .unread, "unread beats working")
    try Check.require(FloatingOrbThreadSelector.aggregateState(candidates: [running, unread, approval]) == .approval,
                      "approval beats unread")
    try Check.require(FloatingOrbThreadSelector.aggregateState(candidates: [approval, running]) == .approval,
                      "approval beats working")

    // Target thread: attention first, then unread, then the bound session, then the newest.
    try Check.require(target([], "X") == nil, "no sessions: no target")
    try Check.require(quick([], "X").isEmpty, "no sessions: no quick-switch sessions")
    try expect(target([approval, unread, running], "R"), "P", "approval outranks the bound running session")
    try expect(target([unread, running], "R"), "U", "unread outranks the bound running session")
    try expect(target([running, idle], "I"), "I", "a bound idle session stays the target when nothing needs attention")
    try expect(target([running, idle], "X"), "R", "a deleted or archived bound session falls back to the newest eligible session")
    try expect(target([running, idle], nil), "R", "unbound: the newest session")
    try expect(target([candidate("P1", attention: true, at: 1), candidate("P2", attention: true, at: 9)], "P1"), "P2",
               "the newest approval wins over an older approval and the bound session")
    try expect(target([candidate("U1", unread: true, at: 3), candidate("U2", unread: true, at: 7)], nil), "U2",
               "the newest unread wins")

    // Quick switch: at most two, deduplicated.
    try expect(quick([running], "R"), ["R"], "a single session: one id, no duplicate")
    try expect(quick([running, idle], "R"), ["R", "I"], "approval-free: the bound running session, then the newest remaining")
    try expect(quick([running, idle], "I"), ["I", "R"], "the bound session first, the running session second")
    try expect(quick([approval, unread, running], nil), ["P", "U"], "approval first, the newest unread second")
    try expect(quick([approval, unread, running], "U"), ["P", "U"], "approval still wins the primary slot")
    try expect(quick([running, idle], "X"), ["R", "I"], "a deleted bound session: newest first, then the rest")
    try expect(quick([candidate("A", at: 1), candidate("B", at: 3), candidate("C", at: 2)], "A"), ["A", "B"],
               "the bound session first, the newest remaining second")
    try expect(quick([approval, idle], "P"), ["P", "I"], "a bound approval is primary without duplicating")
    try expect(quick([candidate("A", running: true, at: 1), candidate("B", running: true, at: 2)], "A"), ["A", "B"],
               "running sessions fill the secondary slot")
    try expect(quick([candidate("A", unread: true, at: 5), candidate("B", running: true, at: 9), candidate("C", at: 1)], "C"),
               ["A", "C"], "unread wins the primary slot and the bound idle session takes the secondary slot")
    print("PASS FloatingOrbThreadSelector: approval > unread > working > idle, deleted bound session falls back, nil on none, "
          + "at most two deduplicated quick-switch sessions")
}

// MARK: - FloatingOrbGeometry

func testGeometry() throws {
    let geometry = FloatingOrbGeometry.self
    try Check.require(geometry.orbDiameter == 48 && geometry.orbPanelPadding == 24 && geometry.orbPanelSize == 96,
                      "orb panel constants changed")
    try Check.require(geometry.edgeSnapThreshold == 12 && geometry.dragThreshold == 5 && geometry.podGap == 10
                      && geometry.screenMargin == 8, "edge snap and pod constants changed")
    try Check.require(geometry.podPreferredSize == CGSize(width: 392, height: 536), "pod preferred size changed")

    func screen(_ uuid: String, _ frame: CGRect, visible: CGRect? = nil) -> FloatingOrbScreenInfo {
        FloatingOrbScreenInfo(uuid: uuid, frame: frame, visibleFrame: visible ?? frame)
    }
    let main = screen("MAIN", CGRect(x: 0, y: 0, width: 1440, height: 900), visible: CGRect(x: 0, y: 25, width: 1440, height: 875))
    let right = screen("RIGHT", CGRect(x: 1440, y: -200, width: 1920, height: 1080))
    let above = screen("ABOVE", CGRect(x: 0, y: 900, width: 1440, height: 900))
    let left = screen("LEFT", CGRect(x: -1440, y: 0, width: 1440, height: 900))

    // Shared edges: only borders that face another display with vertical overlap count.
    let mainBesideRight = geometry.sharedEdges(of: main, among: [main, right])
    try Check.require(!mainBesideRight.left && mainBesideRight.right, "a display to the right shares the main display's right edge")
    let rightBesideMain = geometry.sharedEdges(of: right, among: [main, right])
    try Check.require(rightBesideMain.left && !rightBesideMain.right, "a display to the right shares its own left edge")
    let mainAlone = geometry.sharedEdges(of: main, among: [main])
    try Check.require(!mainAlone.left && !mainAlone.right, "a display never shares an edge with itself")
    let mainStacked = geometry.sharedEdges(of: main, among: [main, above])
    try Check.require(!mainStacked.left && !mainStacked.right, "a stacked display shares no left/right edge")
    let mainBesideLeft = geometry.sharedEdges(of: main, among: [main, left])
    try Check.require(mainBesideLeft.left && !mainBesideLeft.right, "a display to the left shares the main display's left edge")
    try Check.require(geometry.sharedEdges(of: main, among: [main, screen("NEAR", CGRect(x: 1441, y: 0, width: 1920, height: 1080))]).right,
                      "borders within 2pt count as shared")
    try Check.require(!geometry.sharedEdges(of: main, among: [main, screen("FAR", CGRect(x: 1443, y: 0, width: 1920, height: 1080))]).right,
                      "borders 3pt apart are not shared")
    try Check.require(!geometry.sharedEdges(of: main, among: [main, screen("HIGH", CGRect(x: 1440, y: 2000, width: 1920, height: 1080))]).right,
                      "no vertical overlap: not a shared edge")

    // Clamped origin: shared edges disable half-hidden docking, outer edges snap within 12pt.
    let sharedDock = geometry.clampedOrbOrigin(proposedOrigin: CGPoint(x: 1392, y: 400), diameter: 48, screen: main,
                                               allScreens: [main, right], allowEdgeSnap: true)
    try Check.require(sharedDock.dockedEdge == .none, "a shared right edge must not dock (dockedEdge == .none)")
    try Check.samePoint(sharedDock.origin, CGPoint(x: 1392, y: 400), "a shared edge still clamps the orb inside the screen")
    let sharedLeftDock = geometry.clampedOrbOrigin(proposedOrigin: CGPoint(x: 0, y: 400), diameter: 48, screen: main,
                                                   allScreens: [main, left], allowEdgeSnap: true)
    try Check.require(sharedLeftDock.dockedEdge == .none && sharedLeftDock.origin.x == 0,
                      "a shared left edge must not dock")
    let snapped = geometry.clampedOrbOrigin(proposedOrigin: CGPoint(x: 1380, y: 400), diameter: 48, screen: main,
                                            allScreens: [main, above], allowEdgeSnap: true)
    try Check.require(snapped.dockedEdge == .right, "12pt from the outer right edge docks right")
    try Check.samePoint(snapped.origin, CGPoint(x: 1392, y: 400), "docking snaps flush to the edge")
    let tooFar = geometry.clampedOrbOrigin(proposedOrigin: CGPoint(x: 1379, y: 400), diameter: 48, screen: main,
                                           allScreens: [main], allowEdgeSnap: true)
    try Check.require(tooFar.dockedEdge == .none && tooFar.origin.x == 1379, "13pt from the edge does not dock")
    let snappedLeft = geometry.clampedOrbOrigin(proposedOrigin: CGPoint(x: 12, y: 100), diameter: 48, screen: main,
                                                allScreens: [main], allowEdgeSnap: true)
    try Check.require(snappedLeft.dockedEdge == .left && snappedLeft.origin == CGPoint(x: 0, y: 100),
                      "12pt from the outer left edge docks left")
    let tooFarLeft = geometry.clampedOrbOrigin(proposedOrigin: CGPoint(x: 13, y: 100), diameter: 48, screen: main,
                                               allScreens: [main], allowEdgeSnap: true)
    try Check.require(tooFarLeft.dockedEdge == .none && tooFarLeft.origin == CGPoint(x: 13, y: 100),
                      "13pt from the left edge does not dock")
    let overshot = geometry.clampedOrbOrigin(proposedOrigin: CGPoint(x: -30, y: 100), diameter: 48, screen: main,
                                             allScreens: [main], allowEdgeSnap: true)
    try Check.require(overshot.dockedEdge == .left && overshot.origin.x == 0, "dragging past the left edge docks left")
    let noSnap = geometry.clampedOrbOrigin(proposedOrigin: CGPoint(x: 0, y: 100), diameter: 48, screen: main,
                                           allScreens: [main], allowEdgeSnap: false)
    try Check.require(noSnap.dockedEdge == .none && noSnap.origin == CGPoint(x: 0, y: 100),
                      "edge snap disabled: never docks")
    let clampedOnly = geometry.clampedOrbOrigin(proposedOrigin: CGPoint(x: 5000, y: -500), diameter: 48, screen: main,
                                                allScreens: [main], allowEdgeSnap: false)
    try Check.require(clampedOnly.dockedEdge == .none && clampedOnly.origin == CGPoint(x: 1392, y: 25),
                      "origins clamp to the visible frame")
    let nonFinite = geometry.clampedOrbOrigin(proposedOrigin: CGPoint(x: CGFloat.nan, y: CGFloat.infinity), diameter: 48,
                                              screen: main, allScreens: [main], allowEdgeSnap: true)
    try Check.require(nonFinite.dockedEdge == .left && nonFinite.origin == CGPoint(x: 0, y: 25),
                      "non-finite origins fall back to the visible frame's lower-left corner")
    let tiny = screen("TINY", CGRect(x: 0, y: 0, width: 70, height: 100))
    let equidistant = geometry.clampedOrbOrigin(proposedOrigin: CGPoint(x: 11, y: 0), diameter: 48, screen: tiny,
                                                allScreens: [tiny], allowEdgeSnap: true)
    try Check.require(equidistant.dockedEdge == .left && equidistant.origin.x == 0,
                      "equidistant from both outer edges docks left")
    let nearerRight = geometry.clampedOrbOrigin(proposedOrigin: CGPoint(x: 12, y: 0), diameter: 48, screen: tiny,
                                                allScreens: [tiny], allowEdgeSnap: true)
    try Check.require(nearerRight.dockedEdge == .right && nearerRight.origin.x == 22,
                      "nearer to the right edge docks right")

    // Resolved origin: saved placements, first run, unplugged displays.
    let firstRun = geometry.resolvedOrbOrigin(placement: nil, diameter: 48, screens: [main], mainScreenUUID: "MAIN")
    try Check.require(firstRun.screenUUID == "MAIN" && firstRun.dockedEdge == .none,
                      "first run lands undocked on the main display")
    try Check.samePoint(firstRun.origin, CGPoint(x: 1380, y: 322.5), "first run lands lower-middle right")
    let noScreens = geometry.resolvedOrbOrigin(placement: nil, diameter: 48, screens: [], mainScreenUUID: "MAIN")
    try Check.require(noScreens.origin == .zero && noScreens.screenUUID == "MAIN" && noScreens.dockedEdge == .none,
                      "no screens: zero origin on the named main screen")
    let noScreensNoMain = geometry.resolvedOrbOrigin(placement: nil, diameter: 48, screens: [], mainScreenUUID: nil)
    try Check.require(noScreensNoMain.origin == .zero && noScreensNoMain.screenUUID.isEmpty && noScreensNoMain.dockedEdge == .none,
                      "no screens and no main screen: zero origin, empty uuid")
    let onRight = FloatingOrbPlacement(screenUUID: "RIGHT", relX: 0.25, relY: 0.6, dockedEdge: .none)
    let attached = geometry.resolvedOrbOrigin(placement: onRight, diameter: 48, screens: [main, right], mainScreenUUID: "MAIN")
    try Check.require(attached.screenUUID == "RIGHT" && attached.dockedEdge == .none,
                      "an attached external display resolves its own placement")
    try Check.samePoint(attached.origin, CGPoint(x: 1908, y: 419.2), "relative coordinates on the external display")
    let unplugged = geometry.resolvedOrbOrigin(placement: onRight, diameter: 48, screens: [main], mainScreenUUID: "MAIN")
    try Check.require(unplugged.screenUUID == "MAIN" && unplugged.dockedEdge == .none,
                      "an unplugged external display falls back to the main display")
    try Check.samePoint(unplugged.origin, CGPoint(x: 348, y: 521.2),
                        "an unplugged external display keeps the relative coordinates on the main display")
    let saved = geometry.placement(forOrbOrigin: CGPoint(x: 500, y: 300), on: main, dockedEdge: .none)
    try Check.require(saved.screenUUID == "MAIN" && saved.dockedEdge == .none, "placement records the screen and edge")
    let restored = geometry.resolvedOrbOrigin(placement: saved, diameter: 48, screens: [main], mainScreenUUID: "MAIN")
    try Check.samePoint(restored.origin, CGPoint(x: 500, y: 300), "placement round-trips to the same origin")
    let dockedRight = FloatingOrbPlacement(screenUUID: "GONE", relX: 1, relY: 0.5, dockedEdge: .right)
    let dockedOnMain = geometry.resolvedOrbOrigin(placement: dockedRight, diameter: 48, screens: [main], mainScreenUUID: "MAIN")
    try Check.require(dockedOnMain.dockedEdge == .right && dockedOnMain.origin == CGPoint(x: 1392, y: 438.5),
                      "a saved right dock survives on an outer edge")
    let dockedShared = geometry.resolvedOrbOrigin(placement: dockedRight, diameter: 48, screens: [main, right], mainScreenUUID: "MAIN")
    try Check.require(dockedShared.dockedEdge == .none && dockedShared.origin.x == 1392,
                      "a saved right dock is dropped once that edge is shared")
    let dockedLeft = FloatingOrbPlacement(screenUUID: "MAIN", relX: 0, relY: 0.5, dockedEdge: .left)
    let dockedLeftShared = geometry.resolvedOrbOrigin(placement: dockedLeft, diameter: 48, screens: [main, left], mainScreenUUID: "MAIN")
    try Check.require(dockedLeftShared.dockedEdge == .none && dockedLeftShared.origin.x == 0,
                      "a saved left dock is dropped once a display sits on the left")
    let outOfRange = geometry.resolvedOrbOrigin(
        placement: FloatingOrbPlacement(screenUUID: "MAIN", relX: 1.7, relY: -0.3, dockedEdge: .none),
        diameter: 48, screens: [main], mainScreenUUID: "MAIN")
    try Check.samePoint(outOfRange.origin, CGPoint(x: 1392, y: 25), "relative coordinates clamp to [0, 1]")
    let notFinite = geometry.resolvedOrbOrigin(
        placement: FloatingOrbPlacement(screenUUID: "MAIN", relX: Double.nan, relY: Double.infinity, dockedEdge: .none),
        diameter: 48, screens: [main], mainScreenUUID: "MAIN")
    try Check.samePoint(notFinite.origin, CGPoint(x: 1392, y: 25 + 0.34 * 827),
                        "non-finite relative coordinates fall back to the right edge at 0.34 height")
    let nilMain = geometry.resolvedOrbOrigin(placement: nil, diameter: 48, screens: [main, right], mainScreenUUID: nil)
    try Check.require(nilMain.screenUUID == "MAIN", "no main screen uuid: the first screen stands in")
    let unknownMain = geometry.resolvedOrbOrigin(placement: onRight, diameter: 48, screens: [main, right], mainScreenUUID: "NOPE")
    try Check.require(unknownMain.screenUUID == "RIGHT", "an unknown main screen uuid still resolves the placement's screen")
    let unknownPlacement = geometry.resolvedOrbOrigin(
        placement: FloatingOrbPlacement(screenUUID: "NOPE", relX: 0.5, relY: 0.5, dockedEdge: .none),
        diameter: 48, screens: [main, right], mainScreenUUID: "NOPE")
    try Check.require(unknownPlacement.screenUUID == "MAIN", "an unknown placement screen falls back to the first screen")

    // Placement encoding.
    try Check.require(geometry.placement(forOrbOrigin: CGPoint(x: 0, y: 25), on: main, dockedEdge: .left)
                      == FloatingOrbPlacement(screenUUID: "MAIN", relX: 0, relY: 0, dockedEdge: .left),
                      "placement: the lower-left corner is (0, 0)")
    try Check.require(geometry.placement(forOrbOrigin: CGPoint(x: 1392, y: 852), on: main, dockedEdge: .none)
                      == FloatingOrbPlacement(screenUUID: "MAIN", relX: 1, relY: 1, dockedEdge: .none),
                      "placement: the upper-right corner is (1, 1)")
    try Check.require(geometry.placement(forOrbOrigin: CGPoint(x: 9999, y: -9999), on: main, dockedEdge: .none)
                      == FloatingOrbPlacement(screenUUID: "MAIN", relX: 1, relY: 0, dockedEdge: .none),
                      "placement: out-of-range origins clamp")
    let narrow = screen("NARROW", CGRect(x: 0, y: 0, width: 40, height: 40))
    try Check.require(geometry.placement(forOrbOrigin: CGPoint(x: 0, y: 0), on: narrow, dockedEdge: .none)
                      == FloatingOrbPlacement(screenUUID: "NARROW", relX: 0, relY: 0, dockedEdge: .none),
                      "placement: a screen narrower than the orb yields 0")

    // Pod frame: four quadrants, small-screen clamp, overlapsOrb.
    let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let inset = visible.insetBy(dx: 8, dy: 8)
    let pod: (CGPoint, CGRect, CGFloat) -> (frame: CGRect, overlapsOrb: Bool) = { orb, bounds, gap in
        FloatingOrbGeometry.podFrame(orbFrame: CGRect(x: orb.x, y: orb.y, width: 48, height: 48), visibleFrame: bounds, gap: gap)
    }
    let topRight = pod(CGPoint(x: 1380, y: 800), visible, 10)
    try Check.sameRect(topRight.frame, CGRect(x: 978, y: 312, width: 392, height: 536),
                       "pod: an orb top-right opens left, top-aligned to the orb")
    try Check.require(!topRight.overlapsOrb, "pod: top-right clears the orb")
    let bottomLeft = pod(CGPoint(x: 12, y: 20), visible, 10)
    try Check.sameRect(bottomLeft.frame, CGRect(x: 70, y: 20, width: 392, height: 536),
                       "pod: an orb bottom-left opens right, bottom-aligned to the orb")
    try Check.require(!bottomLeft.overlapsOrb, "pod: bottom-left clears the orb")
    let topLeft = pod(CGPoint(x: 12, y: 832), visible, 10)
    try Check.sameRect(topLeft.frame, CGRect(x: 70, y: 344, width: 392, height: 536),
                       "pod: an orb top-left opens right, top-aligned to the orb")
    try Check.require(!topLeft.overlapsOrb, "pod: top-left clears the orb")
    let bottomRight = pod(CGPoint(x: 1380, y: 20), visible, 10)
    try Check.sameRect(bottomRight.frame, CGRect(x: 978, y: 20, width: 392, height: 536),
                       "pod: an orb bottom-right opens left, bottom-aligned to the orb")
    try Check.require(!bottomRight.overlapsOrb, "pod: bottom-right clears the orb")
    for (name, result) in [("top-right", topRight), ("bottom-left", bottomLeft), ("top-left", topLeft), ("bottom-right", bottomRight)] {
        try Check.inside(result.frame, inset, "pod \(name) stays inside the visible frame inset by the margin")
    }
    let centered = pod(CGPoint(x: 696, y: 426), visible, 10)
    try Check.sameRect(centered.frame, CGRect(x: 294, y: 8, width: 392, height: 536),
                       "pod: a centered orb opens left and clamps to the top margin")
    try Check.require(!centered.overlapsOrb, "pod: centered clears the orb")
    let shrunk = pod(CGPoint(x: 306, y: 432), CGRect(x: 0, y: 0, width: 360, height: 480), 10)
    try Check.sameRect(shrunk.frame, CGRect(x: 8, y: 8, width: 344, height: 464), "pod: shrinks to fit a small display")
    try Check.require(shrunk.overlapsOrb, "pod: reports the overlap it cannot avoid on a small display")
    let apart = pod(CGPoint(x: 1370, y: 312), visible, 10)
    try Check.require(!apart.overlapsOrb && apart.frame.maxX == 1360, "pod: a 10pt gap clears the orb")
    let touching = pod(CGPoint(x: 1370, y: 312), visible, 0)
    try Check.require(!touching.overlapsOrb && touching.frame.maxX == 1370, "pod: touching the orb is not an overlap")
    let overlapping = pod(CGPoint(x: 1370, y: 312), visible, -1)
    try Check.require(overlapping.overlapsOrb && overlapping.frame.maxX == 1371, "pod: one point of overlap is reported")
    let smallPod = FloatingOrbGeometry.podFrame(orbFrame: CGRect(x: 1380, y: 800, width: 48, height: 48), visibleFrame: visible,
                                                preferredSize: CGSize(width: 200, height: 100), gap: 10)
    try Check.sameRect(smallPod.frame, CGRect(x: 1170, y: 748, width: 200, height: 100), "pod: a smaller preferred size is kept")

    // Peek frame: expands toward the screen interior and never leaves it.
    let peekSize = CGSize(width: 220, height: 36)
    func peek(_ orb: CGPoint, _ bounds: CGRect) -> CGRect {
        FloatingOrbGeometry.peekFrame(orbFrame: CGRect(x: orb.x, y: orb.y, width: 48, height: 48), peekSize: peekSize,
                                      visibleFrame: bounds)
    }
    try Check.sameRect(peek(CGPoint(x: 1380, y: 400), visible), CGRect(x: 1150, y: 406, width: 220, height: 36),
                       "peek: a right-side orb opens left")
    try Check.sameRect(peek(CGPoint(x: 0, y: 400), visible), CGRect(x: 58, y: 406, width: 220, height: 36),
                       "peek: a left-side orb opens right")
    try Check.sameRect(peek(CGPoint(x: 700, y: 0), visible), CGRect(x: 470, y: 8, width: 220, height: 36),
                       "peek: the top edge clamps")
    try Check.sameRect(peek(CGPoint(x: 700, y: 852), visible), CGRect(x: 470, y: 856, width: 220, height: 36),
                       "peek: the bottom edge clamps")
    try Check.sameRect(peek(CGPoint(x: 1392, y: 0), visible), CGRect(x: 1162, y: 8, width: 220, height: 36),
                       "peek: the top-right corner stays on screen")
    try Check.sameRect(peek(CGPoint(x: 1392, y: 864), visible), CGRect(x: 1162, y: 856, width: 220, height: 36),
                       "peek: the bottom-right corner stays on screen")
    try Check.sameRect(peek(CGPoint(x: 52, y: 26), CGRect(x: 0, y: 0, width: 100, height: 100)),
                       CGRect(x: 8, y: 32, width: 84, height: 36), "peek: shrinks on a tiny display")
    var peeks = 0
    var orbX: CGFloat = 0
    while orbX <= 1392 {
        var orbY: CGFloat = 0
        while orbY <= 852 {
            try Check.inside(peek(CGPoint(x: orbX, y: orbY), visible), inset, "peek at (\(orbX), \(orbY))")
            peeks += 1
            orbY += 48
        }
        orbX += 48
    }

    // Panel and orb frames.
    let panel = geometry.panelFrame(forOrbOrigin: CGPoint(x: 100, y: 100))
    try Check.sameRect(panel, CGRect(x: 76, y: 76, width: 96, height: 96), "panel frame pads the orb by 24pt")
    try Check.sameRect(geometry.orbFrame(forPanelFrame: panel), CGRect(x: 100, y: 100, width: 48, height: 48),
                       "orb frame removes the panel padding")
    print("PASS FloatingOrbGeometry: shared edges, 12pt snap, unplugged-display fallback, four-quadrant pods, small-screen clamp, "
          + "overlapsOrb, \(peeks) peek positions on screen")
}

do {
    try testVisualStateAndPalette()
    try testVisibilityPolicy()
    try testFullScaleOnStage()
    try testSubstantialCoverage()
    try testThreadSelector()
    try testGeometry()
    print("OK: floating chat orb behavior fixture passed")
} catch {
    fputs("FAIL: \(error)\n", stderr)
    exit(1)
}
'''


def locate_toolchain():
    try:
        swiftc = subprocess.check_output(['xcrun', '--find', 'swiftc'], text=True, timeout=30).strip()
        sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        raise ValueError(f'could not locate swiftc / macOS SDK via xcrun: {error}')
    return swiftc, sdk


def run_swift_fixture():
    """Compile the production orb sources with the driver and run it; returns failure strings."""
    label = 'swift fixture'
    for path in FIXTURE_SOURCES:
        if not (ROOT / path).is_file():
            return [f'{label}: missing required source file: {path}']
    try:
        swiftc, sdk = locate_toolchain()
    except ValueError as error:
        return [f'{label}: {error}']
    arch = platform.machine().strip()
    if not arch:
        return [f'{label}: could not determine the host architecture']
    with tempfile.TemporaryDirectory(prefix='tivano-floating-orb-checks-') as temp:
        directory = Path(temp)
        main_path = directory / 'main.swift'
        binary = directory / 'floating-orb-checks'
        main_path.write_text(MAIN_SWIFT, encoding='utf-8')
        command = [
            swiftc, '-O', '-swift-version', '6', '-sdk', sdk, '-target', f'{arch}-apple-macosx15.0',
            '-module-cache-path', str(directory / 'ModuleCache'), '-j', '4',
            *(str(ROOT / path) for path in FIXTURE_SOURCES),
            str(main_path), '-o', str(binary),
        ]
        try:
            compiled = subprocess.run(command, cwd=ROOT, capture_output=True, text=True, timeout=300)
        except (OSError, subprocess.TimeoutExpired) as error:
            return [f'{label}: swiftc did not finish: {error}']
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            return [f'{label}: swiftc exited {compiled.returncode}:\n{detail}']
        try:
            ran = subprocess.run([str(binary)], cwd=directory, capture_output=True, text=True, timeout=60)
        except (OSError, subprocess.TimeoutExpired) as error:
            return [f'{label}: the fixture did not finish: {error}']
        if ran.stdout:
            print(ran.stdout, end='')
        if ran.returncode != 0:
            detail = (ran.stderr or '').strip()
            return [f'{label}: exited {ran.returncode}\n{detail}']
    return []


def main():
    if sys.flags.optimize:
        print('FAIL: run without -O or PYTHONOPTIMIZE; assertions must remain enabled', file=sys.stderr)
        return 1
    sources = {}
    failures = []
    for path in STATIC_SOURCES:
        try:
            sources[path] = (ROOT / path).read_text(encoding='utf-8')
        except OSError as error:
            failures.append(f'source: could not read {path}: {error}')
    for name, check in STATIC_CHECKS:
        try:
            check(sources)
        except ValueError as error:
            failures.append(f'{name}: {error}')
        except KeyError as error:
            failures.append(f'{name}: missing source {error}')
    failures.extend(run_swift_fixture())
    if failures:
        for failure in failures:
            print(f'FAIL: {failure}', file=sys.stderr)
        return 1
    print(f'OK: {len(STATIC_CHECKS)} floating chat orb static guards are intact and the swiftc -O behavior fixture passed')
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except Exception:
        sys.stdout.flush()
        traceback.print_exc()
        print('HINT: this check guards the floating chat orb defaults, its Stage Manager visibility policy and '
              'its panel/window wiring. Change the check in the same commit as the code it guards, with a negative '
              'control, instead of working around it.', file=sys.stderr)
        sys.exit(1)
