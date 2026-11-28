#!/usr/bin/env python3
"""Verify LinkTextView, TextHeightMeasurer, and TextDisplayAudit text display invariants.

Runs static source checks (on comment/string-masked Swift) and a standalone AppKit harness
extracting the real production TextHeightMeasurer, LinkTextView layout/reconciliation logic,
and TextDisplayAudit implementation without launching Tivano.
"""
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
LINK_PARAGRAPH = "Tivano/UI/Markdown/LinkParagraphView.swift"
PROSE_RUN = "Tivano/UI/Markdown/ProseRunView.swift"
TEXT_DISPLAY_AUDIT = "Tivano/UI/Markdown/TextDisplayAudit.swift"
STREAM_VEIL = "Tivano/UI/Markdown/StreamVeil.swift"
ROOT_VIEW = "Tivano/App/Views/RootView.swift"
WINDOW_MANAGER = "Tivano/App/Window/WindowManager.swift"
WINDOW_CHROME = "Tivano/UI/Chrome/WindowChrome.swift"
WORKING_INDICATORS = "Tivano/UI/Common/WorkingIndicators.swift"


def mask_comments_and_strings(source: str) -> str:
    pattern = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|"""[\s\S]*?"""|"(?:\\.|[^"\\])*"')
    return pattern.sub(lambda match: re.sub(r"[^\n]", " ", match.group(0)), source)


def unique_index(source: str, marker: str, path: str = LINK_PARAGRAPH) -> int:
    start = source.find(marker)
    if start < 0:
        raise RuntimeError(f"{path} missing marker: {marker!r}")
    if source.find(marker, start + len(marker)) >= 0:
        raise RuntimeError(f"{path} marker is not unique: {marker!r}")
    return start


def declaration(source: str, masked: str, marker: str, path: str = LINK_PARAGRAPH) -> str:
    start = unique_index(source, marker, path)
    opening = masked.find("{", start)
    if opening < 0:
        raise RuntimeError(f"{path} missing opening brace after {marker!r}")
    depth = 0
    for pos in range(opening, len(masked)):
        ch = masked[pos]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return source[start : pos + 1]
    raise RuntimeError(f"{path} unbalanced braces for {marker!r}")


def extract_section_to_class_end(
    class_source: str, section_marker: str, path: str = LINK_PARAGRAPH
) -> str:
    if not class_source.endswith("}"):
        raise RuntimeError(f"{path} extracted class declaration does not end with '}}'")
    inner = class_source[:-1]
    start = unique_index(inner, section_marker, path)
    extracted = inner[start:].rstrip()
    for required in (
        "debugHeightHealDisabled",
        "scheduleReconcile(",
        "scheduleRecheck()",
        "cancelPendingRecheck()",
        "reconcileDisplay(",
        "TextDisplayAudit.audit(",
    ):
        if required not in extracted:
            raise RuntimeError(
                f"{path} Display reconciliation section missing {required!r}"
            )
    return extracted


def strip_top_level_imports(source: str) -> str:
    return "\n".join(
        line for line in source.splitlines() if not line.startswith("import ")
    )


def find_closures_after(masked: str, marker: str, path: str) -> list[str]:
    results = []
    pos = 0
    while True:
        idx = masked.find(marker, pos)
        if idx < 0:
            break
        opening = masked.find("{", idx + len(marker))
        if opening < 0:
            break
        depth = 0
        end = -1
        for cursor in range(opening, len(masked)):
            ch = masked[cursor]
            if ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    end = cursor + 1
                    break
        if end < 0:
            raise RuntimeError(f"{path} unbalanced braces after {marker!r}")
        results.append(masked[idx:end])
        pos = end
    return results


def split_top_level_comma(text: str) -> list[str]:
    parts: list[str] = []
    depth = 0
    start = 0
    for idx, ch in enumerate(text):
        if ch in "([{<":
            depth += 1
        elif ch in ")]}>":
            depth -= 1
        elif ch == "," and depth == 0:
            part = text[start:idx].strip()
            if part:
                parts.append(part)
            start = idx + 1
    tail = text[start:].strip()
    if tail:
        parts.append(tail)
    return parts


def build_prose_text_layout_init(decl: str, path: str) -> str:
    """Build a Swift initializer call `ProseTextLayout(...)` for a non-empty `text: NSAttributedString`."""
    masked = mask_comments_and_strings(decl)
    opening = masked.find("{")
    if opening < 0:
        raise RuntimeError(f"{path} ProseTextLayout missing opening brace")
    # Collect top-level body (depth == 1), collapsing nested `{...}` blocks into `{}`.
    top_chars: list[str] = []
    depth = 0
    for ch in masked[opening:]:
        if ch == "{":
            depth += 1
            if depth == 2:
                top_chars.append("{}")
        elif ch == "}":
            depth -= 1
            if depth == 0:
                break
        elif depth == 1:
            top_chars.append(ch)
    top_level = "".join(top_chars)

    def value_for_type(param_name: str, type_str: str) -> tuple[str, bool]:
        cleaned = type_str.strip()
        cleaned = re.sub(r"^@\w+(?:\([^)]*\))?\s+", "", cleaned)
        if cleaned in ("NSAttributedString", "NSAttributedString?"):
            return "text", True
        if cleaned == "Int":
            return "0", False
        if cleaned == "Bool":
            return "false", False
        if cleaned in ("CGFloat", "Double"):
            return "300", False
        if cleaned == "WeakView":
            return "WeakView()", False
        if cleaned.endswith("?"):
            return "nil", False
        raise RuntimeError(
            f"{path} ProseTextLayout has unsupported required parameter {param_name!r}: {type_str!r}"
        )

    init_match = re.search(r"\binit\s*\(", top_level)
    if init_match:
        p_start = init_match.end()
        p_depth = 1
        p_end = -1
        for cursor in range(p_start, len(top_level)):
            ch = top_level[cursor]
            if ch == "(":
                p_depth += 1
            elif ch == ")":
                p_depth -= 1
                if p_depth == 0:
                    p_end = cursor
                    break
        if p_end < 0:
            raise RuntimeError(f"{path} ProseTextLayout init has unbalanced parentheses")
        raw_params = split_top_level_comma(top_level[p_start:p_end])
        args: list[str] = []
        has_attributed = False
        for raw_param in raw_params:
            if "=" in raw_param:
                continue
            if ":" not in raw_param:
                raise RuntimeError(f"{path} ProseTextLayout init parameter missing ':': {raw_param!r}")
            lhs, rhs = raw_param.split(":", 1)
            names = lhs.strip().split()
            if not names:
                raise RuntimeError(f"{path} ProseTextLayout init parameter missing name: {raw_param!r}")
            ext = names[0]
            val, is_attr = value_for_type(ext, rhs)
            has_attributed = has_attributed or is_attr
            args.append(val if ext == "_" else f"{ext}: {val}")
        if not has_attributed:
            raise RuntimeError(f"{path} ProseTextLayout init does not accept NSAttributedString")
        return f"ProseTextLayout({', '.join(args)})"

    # Synthesized memberwise init: collect non-static, non-computed stored properties without defaults.
    args = []
    has_attributed = False
    prop_pattern = re.compile(
        r"^\s*(?:(?:fileprivate|internal|public|private)\s+)?(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*([^={}\n]+?)\s*$"
    )
    for raw_line in top_level.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("static ") or " static " in line:
            continue
        if "=" in line or "{" in line or "}" in line:
            continue
        match = prop_pattern.match(line)
        if not match:
            continue
        name, type_str = match.group(1), match.group(2)
        val, is_attr = value_for_type(name, type_str)
        has_attributed = has_attributed or is_attr
        args.append(f"{name}: {val}")
    if not has_attributed:
        raise RuntimeError(
            f"{path} ProseTextLayout has no stored NSAttributedString property or explicit init"
        )
    return f"ProseTextLayout({', '.join(args)})"


# --- Read sources ---

link_paragraph_source = (ROOT / LINK_PARAGRAPH).read_text()
masked_link_paragraph = mask_comments_and_strings(link_paragraph_source)

prose_run_source = (ROOT / PROSE_RUN).read_text()
masked_prose_run = mask_comments_and_strings(prose_run_source)

audit_source = (ROOT / TEXT_DISPLAY_AUDIT).read_text()
masked_audit = mask_comments_and_strings(audit_source)

stream_veil_source = (ROOT / STREAM_VEIL).read_text()
masked_stream_veil = mask_comments_and_strings(stream_veil_source)

root_view_source = (ROOT / ROOT_VIEW).read_text()
masked_root_view = mask_comments_and_strings(root_view_source)

window_manager_source = (ROOT / WINDOW_MANAGER).read_text()
masked_window_manager = mask_comments_and_strings(window_manager_source)

window_chrome_source = (ROOT / WINDOW_CHROME).read_text()
masked_window_chrome = mask_comments_and_strings(window_chrome_source)

working_indicators_source = (ROOT / WORKING_INDICATORS).read_text()
masked_working_indicators = mask_comments_and_strings(working_indicators_source)


# --- Extract primary declarations ---

measurer_decl = declaration(
    link_paragraph_source,
    masked_link_paragraph,
    "@MainActor\nfinal class TextHeightMeasurer",
    LINK_PARAGRAPH,
)

link_text_view_decl = declaration(
    link_paragraph_source,
    masked_link_paragraph,
    "final class LinkTextView: NSTextView",
    LINK_PARAGRAPH,
)
masked_link_text_view = mask_comments_and_strings(link_text_view_decl)

link_text_veil_decl = declaration(
    stream_veil_source,
    masked_stream_veil,
    "final class LinkTextVeil",
    STREAM_VEIL,
)
masked_link_text_veil = mask_comments_and_strings(link_text_veil_decl)


# --- A. Static checks (on comment/string-masked sources) ---

static_count = 0


def static_check(condition: bool, message: str) -> None:
    global static_count
    if not condition:
        raise RuntimeError(message)
    static_count += 1


for forbidden in (
    "widthTracksTextView = true",
    "isVerticallyResizable = true",
    "autoresizingMask",
    "paintedGeneration",
    "noteReportedHeight",
    "healAttempt",
):
    static_check(
        forbidden not in masked_link_text_view,
        f"{LINK_PARAGRAPH} LinkTextView must not contain {forbidden!r}",
    )

# The display container's width is set in exactly one place: setFrameSize.
set_container_decl = declaration(
    link_text_view_decl, masked_link_text_view, "    private func setContainerWidth(_ width: CGFloat)", LINK_PARAGRAPH
)
static_check(
    masked_link_text_view.count("containerSize =") == 1
    and mask_comments_and_strings(set_container_decl).count("containerSize =") == 1,
    f"{LINK_PARAGRAPH} LinkTextView must set containerSize only in setContainerWidth",
)
match_decl = declaration(
    link_text_view_decl, masked_link_text_view, "    private func matchContainerToBounds()", LINK_PARAGRAPH
)
will_draw_decl = declaration(
    link_text_view_decl, masked_link_text_view, "    override func viewWillDraw()", LINK_PARAGRAPH
)
set_frame_decl = declaration(
    link_text_view_decl, masked_link_text_view, "    override func setFrameSize(_ newSize: NSSize)", LINK_PARAGRAPH
)
hit_test_decl = declaration(
    link_text_view_decl, masked_link_text_view, "    override func hitTest(_ point: NSPoint) -> NSView?", LINK_PARAGRAPH
)
# Whatever width a measurement leaves, the shown width is restored before drawing,
# on every frame change, on every hit test and at the start of every reconcile.
for label, decl in (
    ("viewWillDraw()", will_draw_decl),
    ("setFrameSize(_:)", set_frame_decl),
    ("hitTest(_:)", hit_test_decl),
):
    static_check(
        "matchContainerToBounds()" in mask_comments_and_strings(decl),
        f"{LINK_PARAGRAPH} LinkTextView.{label} must call matchContainerToBounds()",
    )

async_after_count = masked_link_text_view.count("asyncAfter")
static_check(
    async_after_count == 1,
    f"{LINK_PARAGRAPH} LinkTextView must contain 'asyncAfter' exactly once (found {async_after_count})",
)

init_decl = declaration(
    link_text_view_decl, masked_link_text_view, "    init() {", LINK_PARAGRAPH
)
masked_init = mask_comments_and_strings(init_decl)
for required in (
    "isVerticallyResizable = false",
    "isHorizontallyResizable = false",
    "widthTracksTextView = false",
    "backgroundLayoutEnabled = false",
):
    static_check(
        required in masked_init,
        f"{LINK_PARAGRAPH} LinkTextView.init() missing {required!r}",
    )

height_decl = declaration(
    link_text_view_decl,
    masked_link_text_view,
    "    func height(forWidth width: CGFloat) -> CGFloat",
    LINK_PARAGRAPH,
)
masked_height = mask_comments_and_strings(height_decl)
static_check(
    "heightMeasurer.measure(" in masked_height,
    f"{LINK_PARAGRAPH} LinkTextView.height(forWidth:) must call heightMeasurer.measure(",
)

reconcile_trigger_markers = (
    "    private func invalidateMeasuredText()",
    "    override func setFrameSize(_ newSize: NSSize)",
    "    override func viewDidMoveToWindow()",
    "    override func viewDidUnhide()",
    "    @objc private func windowDidChangeOcclusionState(_ notification: Notification)",
)
reconcile_trigger_decls = {}
for marker in reconcile_trigger_markers:
    decl = declaration(link_text_view_decl, masked_link_text_view, marker, LINK_PARAGRAPH)
    masked_decl = mask_comments_and_strings(decl)
    static_check(
        "scheduleReconcile(" in masked_decl,
        f"{LINK_PARAGRAPH} {marker.strip()} must call scheduleReconcile(",
    )
    reconcile_trigger_decls[marker] = decl

non_finite_hint_pattern = re.compile(
    r"CGSize\s*\(\s*width\s*:\s*width\s*,\s*height\s*:\s*nsView\.cachedHeightHint\s*\)"
)

for path, full_source, masked_source, struct_marker in (
    (LINK_PARAGRAPH, link_paragraph_source, masked_link_paragraph, "struct LinkParagraphView: NSViewRepresentable"),
    (PROSE_RUN, prose_run_source, masked_prose_run, "struct ProseRunRepresentable: NSViewRepresentable"),
    (PROSE_RUN, prose_run_source, masked_prose_run, "struct StreamingProseRunRepresentable: NSViewRepresentable"),
):
    struct_decl = declaration(full_source, masked_source, struct_marker, path)
    masked_struct = mask_comments_and_strings(struct_decl)
    _ = declaration(struct_decl, masked_struct, "private func syncContent(", path)
    static_count += 1
    for method_marker in ("func makeNSView(", "func updateNSView(", "func sizeThatFits("):
        method_decl = declaration(struct_decl, masked_struct, method_marker, path)
        masked_method = mask_comments_and_strings(method_decl)
        static_check(
            "syncContent(" in masked_method,
            f"{path} {struct_marker} {method_marker.strip()} must call syncContent(",
        )
        if method_marker == "func sizeThatFits(":
            static_check(
                not bool(non_finite_hint_pattern.search(masked_method)),
                f"{path} {struct_marker} sizeThatFits must not return non-finite CGSize(width: width, height: nsView.cachedHeightHint)",
            )

prose_text_layout_start = unique_index(prose_run_source, "struct ProseTextLayout: Layout", PROSE_RUN)
prose_text_layout_decl = declaration(
    prose_run_source,
    masked_prose_run,
    "struct ProseTextLayout: Layout",
    PROSE_RUN,
)
static_count += 1
prefix_before_layout = prose_run_source[max(0, prose_text_layout_start - 48) : prose_text_layout_start]
prose_text_layout_swift = (
    "@MainActor\n" + prose_text_layout_decl
    if any("@MainActor" in line for line in prefix_before_layout.splitlines()[-2:])
    else prose_text_layout_decl
)
prose_text_layout_init_expr = build_prose_text_layout_init(prose_text_layout_decl, PROSE_RUN)

prose_run_view_decl = declaration(
    prose_run_source,
    masked_prose_run,
    "struct ProseRunView: View, Equatable",
    PROSE_RUN,
)
masked_prose_run_view = mask_comments_and_strings(prose_run_view_decl)
prose_run_body_decl = declaration(
    prose_run_view_decl,
    masked_prose_run_view,
    "var body: some View",
    PROSE_RUN,
)
static_check(
    bool(re.search(r"\bProseTextLayout\b", mask_comments_and_strings(prose_run_body_decl))),
    f"{PROSE_RUN} ProseRunView.body must use ProseTextLayout",
)
static_check(
    "chatColumnInitialTimelineWidth" not in masked_prose_run_view,
    f"{PROSE_RUN} ProseRunView must not read chatColumnInitialTimelineWidth",
)

prose_run_rep_decl = declaration(
    prose_run_source,
    masked_prose_run,
    "struct ProseRunRepresentable: NSViewRepresentable",
    PROSE_RUN,
)
masked_prose_run_rep = mask_comments_and_strings(prose_run_rep_decl)
prose_prepare_decl = declaration(
    prose_run_rep_decl,
    masked_prose_run_rep,
    "static func prepare(",
    PROSE_RUN,
)
static_check(
    "fixAttributes(" in mask_comments_and_strings(prose_prepare_decl),
    f"{PROSE_RUN} ProseRunRepresentable.prepare must call fixAttributes",
)

static_check(
    "noteReportedHeight" not in masked_prose_run,
    f"{PROSE_RUN} must not contain 'noteReportedHeight'",
)

for forbidden in ("asyncAfter", "Timer", ".string"):
    static_check(
        forbidden not in masked_audit,
        f"{TEXT_DISPLAY_AUDIT} must not contain {forbidden!r}",
    )
for required in (
    "maxLogsPerProcess",
    ".fault(",
    "zeroHeight",
    "hasHiddenOrTransparentAncestor",
    "visibleRect.intersection(bounds)",
    "firstSizedAncestor(",
    "func firstZeroHeightAncestor(",
    "resolveAuditWidth(",
):
    static_check(
        required in masked_audit,
        f"{TEXT_DISPLAY_AUDIT} missing required {required!r}",
    )
static_check(
    '"zero_height"' in audit_source,
    f'{TEXT_DISPLAY_AUDIT} missing required \'"zero_height"\'',
)
alpha_scan_blocks = find_closures_after(
    masked_audit, "performAsCurrentDrawingAppearance", TEXT_DISPLAY_AUDIT
)
static_check(
    len(alpha_scan_blocks) == 1
    and bool(re.search(r"transparentTextAlphaThreshold[\s\S]*?\b(?:break|return)\b", alpha_scan_blocks[0])),
    f"{TEXT_DISPLAY_AUDIT} step 2f must break early on opaque alpha",
)

for required in (
    "var isDissolving: Bool",
    "func reconcileVisibility(",
    "view.window != nil",
):
    static_check(
        required in masked_link_text_veil,
        f"{STREAM_VEIL} LinkTextVeil missing {required!r}",
    )

# No synchronous layoutSubtreeIfNeeded() during column switch/cover/recycle or titlebar reset,
# and keep key-view loop auto-recalculation on with hosting/text shells excluded from key view loop.
thread_columns_decl = declaration(
    root_view_source,
    masked_root_view,
    "struct ThreadColumns: NSViewRepresentable",
    ROOT_VIEW,
)
masked_thread_columns = mask_comments_and_strings(thread_columns_decl)
coordinator_decl = declaration(
    thread_columns_decl,
    masked_thread_columns,
    "final class Coordinator",
    ROOT_VIEW,
)
masked_coordinator = mask_comments_and_strings(coordinator_decl)
for method_name, method_marker in (
    ("cover", "func cover("),
    ("show", "func show("),
    ("recycle", "func recycle("),
):
    method_decl = declaration(coordinator_decl, masked_coordinator, method_marker, ROOT_VIEW)
    static_check(
        "layoutSubtreeIfNeeded(" not in mask_comments_and_strings(method_decl),
        f"{ROOT_VIEW} ThreadColumns.Coordinator.{method_name} must not call layoutSubtreeIfNeeded()",
    )

root_layout_count = masked_root_view.count("layoutSubtreeIfNeeded(")
static_check(
    root_layout_count <= 1,
    f"{ROOT_VIEW} allows at most 1 layoutSubtreeIfNeeded() call (found {root_layout_count})",
)
if root_layout_count == 1:
    prebuild_decl = declaration(coordinator_decl, masked_coordinator, "func prebuild(", ROOT_VIEW)
    masked_prebuild = mask_comments_and_strings(prebuild_decl)
    static_check(
        masked_prebuild.count("layoutSubtreeIfNeeded(") == 1,
        f"{ROOT_VIEW} the only allowed layoutSubtreeIfNeeded() must be inside ThreadColumns.Coordinator.prebuild",
    )
    prebuild_async_blocks = find_closures_after(masked_prebuild, "DispatchQueue.main.async", ROOT_VIEW)
    static_check(
        any("layoutSubtreeIfNeeded(" in block for block in prebuild_async_blocks),
        f"{ROOT_VIEW} ThreadColumns.Coordinator.prebuild layoutSubtreeIfNeeded() must run inside DispatchQueue.main.async",
    )

static_check(
    "window.autorecalculatesKeyViewLoop = true" in masked_window_chrome,
    f"{WINDOW_CHROME} must set window.autorecalculatesKeyViewLoop = true",
)
reset_traffic_lights_decl = declaration(
    window_chrome_source,
    masked_window_chrome,
    "static func resetTrafficLights(",
    WINDOW_CHROME,
)
static_check(
    "layoutSubtreeIfNeeded(" not in mask_comments_and_strings(reset_traffic_lights_decl),
    f"{WINDOW_CHROME} resetTrafficLights must not call layoutSubtreeIfNeeded()",
)

place_traffic_lights_decl = declaration(
    window_chrome_source,
    masked_window_chrome,
    "static func placeTrafficLights(",
    WINDOW_CHROME,
)
masked_place_traffic_lights = mask_comments_and_strings(place_traffic_lights_decl)
animated_traffic_light_blocks = find_closures_after(
    masked_place_traffic_lights, "NSAnimationContext.runAnimationGroup", WINDOW_CHROME
)
non_animated_place_traffic_lights = masked_place_traffic_lights
for anim_block in animated_traffic_light_blocks:
    non_animated_place_traffic_lights = non_animated_place_traffic_lights.replace(anim_block, "")
static_check(
    "layoutSubtreeIfNeeded(" not in non_animated_place_traffic_lights,
    f"{WINDOW_CHROME} placeTrafficLights non-animated branch must not call layoutSubtreeIfNeeded()",
)

frame_hosting_decl = declaration(
    window_manager_source,
    masked_window_manager,
    "final class FrameHostingView: NSHostingView<AnyView>",
    WINDOW_MANAGER,
)
masked_frame_hosting = mask_comments_and_strings(frame_hosting_decl)
can_become_key_view_pattern = re.compile(
    r"override\s+var\s+canBecomeKeyView\s*:\s*Bool\s*\{\s*(?:return\s+)?false\s*\}"
)
static_check(
    bool(can_become_key_view_pattern.search(masked_frame_hosting)),
    f"{WINDOW_MANAGER} FrameHostingView must override canBecomeKeyView to return false",
)

spinner_layer_decl = declaration(
    working_indicators_source,
    masked_working_indicators,
    "final class SpinnerLayerView: NSView",
    WORKING_INDICATORS,
)
masked_spinner_layer = mask_comments_and_strings(spinner_layer_decl)
static_check(
    bool(can_become_key_view_pattern.search(masked_spinner_layer)),
    f"{WORKING_INDICATORS} SpinnerLayerView must override canBecomeKeyView to return false",
)
spinner_invalidation_total = masked_spinner_layer.count("invalidateIntrinsicContentSize(")
spinner_async_blocks = find_closures_after(
    masked_spinner_layer, "DispatchQueue.main.async", WORKING_INDICATORS
)
spinner_invalidation_in_async = sum(
    block.count("invalidateIntrinsicContentSize(") for block in spinner_async_blocks
)
static_check(
    spinner_invalidation_total >= 1
    and spinner_invalidation_total == spinner_invalidation_in_async,
    f"{WORKING_INDICATORS} SpinnerLayerView must call invalidateIntrinsicContentSize() only inside DispatchQueue.main.async (total={spinner_invalidation_total}, async={spinner_invalidation_in_async})",
)
static_check(
    not bool(can_become_key_view_pattern.search(masked_link_text_view)),
    f"{LINK_PARAGRAPH} LinkTextView must not unconditionally exclude paragraphs from the Tab key-view loop",
)
link_key_view_decl = declaration(
    link_text_view_decl,
    masked_link_text_view,
    "    override var canBecomeKeyView: Bool",
    LINK_PARAGRAPH,
)
masked_link_key_view = mask_comments_and_strings(link_key_view_decl)
for required_token in ("super.canBecomeKeyView", "bounds.width > 0", "bounds.height > 0"):
    static_check(
        required_token in masked_link_key_view,
        f"{LINK_PARAGRAPH} LinkTextView.canBecomeKeyView missing {required_token!r}",
    )

# Verify stored property declarations referenced by extracted LinkTextView methods.
REQUIRED_STORED_PROPERTIES = (
    "    private var lastMeasuredHeight: CGFloat = 0",
    "    private lazy var heightMeasurer = TextHeightMeasurer(storage: storage)",
    "    let streamVeil = LinkTextVeil()",
    "    private let storage = NSTextStorage()",
    "    private var measuredHeights: [CGFloat: CGFloat] = [:]",
    "    private var measuredWidthOrder: [CGFloat] = []",
    "    private var intrinsicInvalidationQueued = false",
    "    private var renderedSource: NSAttributedString?",
)
for prop_decl in REQUIRED_STORED_PROPERTIES:
    unique_index(masked_link_text_view, prop_decl, LINK_PARAGRAPH)
    static_count += 1

print(f"PASS {static_count} static text display invariant checks")


# --- B. Extract remaining runtime harness pieces ---

matches_rendered_decl = declaration(
    link_text_view_decl,
    masked_link_text_view,
    "    func matchesRendered(_ text: NSAttributedString) -> Bool",
    LINK_PARAGRAPH,
)
queue_invalidation_decl = declaration(
    link_text_view_decl,
    masked_link_text_view,
    "    private func queueIntrinsicContentSizeInvalidation()",
    LINK_PARAGRAPH,
)
measure_fallback_decl = declaration(
    link_text_view_decl,
    masked_link_text_view,
    "    func measureForFallbackWidth(_ width: CGFloat) -> CGFloat",
    LINK_PARAGRAPH,
)
intrinsic_size_decl = declaration(
    link_text_view_decl,
    masked_link_text_view,
    "    override var intrinsicContentSize: NSSize",
    LINK_PARAGRAPH,
)
view_will_move_decl = declaration(
    link_text_view_decl,
    masked_link_text_view,
    "    override func viewWillMove(toWindow newWindow: NSWindow?)",
    LINK_PARAGRAPH,
)
reconciliation_section = extract_section_to_class_end(
    link_text_view_decl,
    "    // MARK: - Display reconciliation",
    LINK_PARAGRAPH,
)

extracted_methods = [
    init_decl,
    set_container_decl,
    match_decl,
    will_draw_decl,
    reconcile_trigger_decls["    private func invalidateMeasuredText()"],
    matches_rendered_decl,
    height_decl,
    queue_invalidation_decl,
    measure_fallback_decl,
    intrinsic_size_decl,
    link_key_view_decl,
    reconcile_trigger_decls["    override func setFrameSize(_ newSize: NSSize)"],
    view_will_move_decl,
    reconcile_trigger_decls["    override func viewDidMoveToWindow()"],
    reconcile_trigger_decls[
        "    @objc private func windowDidChangeOcclusionState(_ notification: Notification)"
    ],
    reconcile_trigger_decls["    override func viewDidUnhide()"],
]

swift = r'''
import AppKit
import Combine
import Foundation
import SwiftUI
import os

enum RichLink {
    static func armMemoryPressure() {}
}

@MainActor
final class LinkTextVeil {
    var isDissolving = false
    func reconcileVisibility(_ view: NSTextView) {}
}

final class WeakView {
    weak var value: NSView?
    init(_ value: NSView? = nil) { self.value = value }
}
'''

swift += "\n" + strip_top_level_imports(audit_source) + "\n"
swift += "\n" + measurer_decl + "\n"
swift += r'''
#if DEBUG
enum ProseRunRepresentable {
    @MainActor static var debugZeroHeightMarker: String?
    @MainActor static var debugZeroHeightUntil = Date.distantPast
}
#endif
'''
swift += "\n" + prose_text_layout_swift + "\n"
swift += r'''
@MainActor
final class ProseLayoutResultBox {
    var measured = false
    var zero: CGSize = .zero
    var unspecified: CGSize = .zero
    var infinity: CGSize = .zero
    var width300: CGSize = .zero
}

struct ProseTextLayoutProbe: Layout {
    let inner: ProseTextLayout
    let box: ProseLayoutResultBox

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        MainActor.assumeIsolated {
            var innerCache = inner.makeCache(subviews: subviews)
            let sZero = inner.sizeThatFits(proposal: .zero, subviews: subviews, cache: &innerCache)
            let sUnspecified = inner.sizeThatFits(proposal: .unspecified, subviews: subviews, cache: &innerCache)
            let sInfinity = inner.sizeThatFits(proposal: ProposedViewSize(width: .infinity, height: nil), subviews: subviews, cache: &innerCache)
            let s300 = inner.sizeThatFits(proposal: ProposedViewSize(width: 300, height: nil), subviews: subviews, cache: &innerCache)
            box.zero = sZero
            box.unspecified = sUnspecified
            box.infinity = sInfinity
            box.width300 = s300
            box.measured = true
            return s300
        }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        MainActor.assumeIsolated {
            var innerCache = inner.makeCache(subviews: subviews)
            inner.placeSubviews(in: bounds, proposal: proposal, subviews: subviews, cache: &innerCache)
        }
    }
}
'''

swift += r'''
@MainActor
class Base: NSTextView {
    var invalidationCount = 0
    var layoutInvalidationCount = 0
    var redrawRects: [NSRect] = []
    var markedNeedsDisplay = false
    var onInvalidate: (() -> Void)?
    private var customOnInvalidateLayout: (() -> Void)?
    var onInvalidateLayout: (() -> Void)? {
        get {
            { [weak self] in
                guard let self else { return }
                self.layoutInvalidationCount += 1
                self.customOnInvalidateLayout?()
            }
        }
        set {
            customOnInvalidateLayout = newValue
        }
    }

    func resetCounters() {
        invalidationCount = 0
        layoutInvalidationCount = 0
        redrawRects.removeAll()
        markedNeedsDisplay = false
    }

    override func invalidateIntrinsicContentSize() {
        invalidationCount += 1
        super.invalidateIntrinsicContentSize()
        onInvalidate?()
    }

    override var needsDisplay: Bool {
        get { super.needsDisplay }
        set {
            if newValue {
                markedNeedsDisplay = true
                redrawRects.append(bounds)
            }
            super.needsDisplay = newValue
        }
    }

    override func setNeedsDisplay(_ rect: NSRect, avoidAdditionalLayout flag: Bool) {
        redrawRects.append(rect)
        super.setNeedsDisplay(rect, avoidAdditionalLayout: flag)
    }
}

@MainActor
final class Probe: Base {
'''

for prop_decl in REQUIRED_STORED_PROPERTIES:
    swift += prop_decl + "\n"

swift += r'''
    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    func setMeasuredText(_ text: NSAttributedString) {
        textStorage?.setAttributedString(text)
        renderedSource = (text.copy() as? NSAttributedString) ?? NSAttributedString(attributedString: text)
        invalidateMeasuredText()
    }

    func noteAppended() {
        renderedSource = nil
        invalidateMeasuredText()
    }
'''

for method in extracted_methods:
    swift += "\n" + method + "\n"
swift += "\n" + reconciliation_section + "\n"

swift += r'''
}

typealias LinkTextView = Probe

@MainActor
final class TrackingHostView: NSView {
    var needsLayoutCount = 0

    override var needsLayout: Bool {
        get { super.needsLayout }
        set {
            if newValue { needsLayoutCount += 1 }
            super.needsLayout = newValue
        }
    }
}

@MainActor
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class SyncHostModel: ObservableObject {
    @Published var text: String
    @Published var settled = false

    init(text: String) {
        self.text = text
    }
}

@MainActor
final class WeakProbeBox {
    weak var value: Probe?
}

struct SyncProbeRepresentable: NSViewRepresentable {
    let text: String
    let layoutRevision: Int
    let onInvalidateLayout: () -> Void
    let onHost: (Probe) -> Void

    @MainActor
    final class Coordinator {
        var lastText: String?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    private func syncContent(_ view: Probe, coordinator: Coordinator) {
        view.onInvalidateLayout = onInvalidateLayout
        if coordinator.lastText != text {
            coordinator.lastText = text
            view.setMeasuredText(Checks.attributedParagraph(text))
        }
    }

    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        syncContent(view, coordinator: context.coordinator)
        onHost(view)
        return view
    }

    func updateNSView(_ view: Probe, context: Context) {
        _ = layoutRevision
        syncContent(view, coordinator: context.coordinator)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Probe, context: Context) -> CGSize? {
        syncContent(nsView, coordinator: context.coordinator)
        guard let width = proposal.width else { return nil }
        guard width > 0 else { return .zero }
        guard width.isFinite else {
            return CGSize(width: width, height: nsView.height(forWidth: 300))
        }
        return CGSize(width: width, height: nsView.height(forWidth: width))
    }
}

struct SyncProbeEquatableView: View, Equatable {
    let text: String
    let box: WeakProbeBox
    @State private var layoutRevision = 0

    nonisolated static func == (lhs: SyncProbeEquatableView, rhs: SyncProbeEquatableView) -> Bool {
        lhs.text == rhs.text
    }

    var body: some View {
        SyncProbeRepresentable(
            text: text,
            layoutRevision: layoutRevision,
            onInvalidateLayout: { layoutRevision &+= 1 },
            onHost: { [weak box] view in box?.value = view }
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SyncProbeRootView: View {
    @ObservedObject var model: SyncHostModel
    let streamingBox: WeakProbeBox
    let settledBox: WeakProbeBox

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.settled {
                SyncProbeEquatableView(text: model.text, box: settledBox)
                    .equatable()
            } else {
                SyncProbeEquatableView(text: model.text, box: streamingBox)
                    .equatable()
            }
            Spacer(minLength: 0)
        }
        .frame(width: 300, alignment: .topLeading)
    }
}

@MainActor
final class TestFrameHostingView: NSHostingView<AnyView> {
    static private(set) var nestedOrReentrantLayoutCount = 0
    private static var activeLayoutHosts: [ObjectIdentifier] = []
    private var selfLayoutDepth = 0

    static func resetLayoutReentryCount() {
        nestedOrReentrantLayoutCount = 0
    }

    required init(rootView: AnyView) {
        super.init(rootView: rootView)
        sizingOptions = []
        safeAreaRegions = []
        translatesAutoresizingMaskIntoConstraints = true
        autoresizingMask = [.width, .height]
    }

    @MainActor required dynamic init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var canBecomeKeyView: Bool { false }

    override func layout() {
        if selfLayoutDepth > 0 || !Self.activeLayoutHosts.isEmpty {
            Self.nestedOrReentrantLayoutCount += 1
        }
        let hostID = ObjectIdentifier(self)
        Self.activeLayoutHosts.append(hostID)
        selfLayoutDepth += 1
        defer {
            selfLayoutDepth -= 1
            if Self.activeLayoutHosts.last == hostID {
                Self.activeLayoutHosts.removeLast()
            } else if let idx = Self.activeLayoutHosts.lastIndex(of: hostID) {
                Self.activeLayoutHosts.remove(at: idx)
            }
        }
        super.layout()
    }
}

@MainActor
final class NestedColumnSwitchModel: ObservableObject {
    @Published var selectedColumn: Int = 0
}

@MainActor
final class SimulatedColumnPaneView: NSView {
    override func layout() {
        super.layout()
        for subview in subviews where !subview.isHidden {
            if subview.frame != bounds {
                subview.frame = bounds
            }
        }
    }
}

struct SimulatedThreadColumns: NSViewRepresentable {
    let selectedColumn: Int
    let columnAModel: SyncHostModel
    let columnBModel: SyncHostModel
    let boxAStreaming: WeakProbeBox
    let boxASettled: WeakProbeBox
    let boxBStreaming: WeakProbeBox
    let boxBSettled: WeakProbeBox

    @MainActor
    final class Coordinator {
        var columns: [Int: TestFrameHostingView] = [:]
        var shown: Int?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> SimulatedColumnPaneView {
        SimulatedColumnPaneView()
    }

    func updateNSView(_ pane: SimulatedColumnPaneView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.shown != selectedColumn else { return }
        if let old = coordinator.shown, let previous = coordinator.columns[old] {
            previous.isHidden = true
            previous.autoresizingMask = []
        }
        if let kept = coordinator.columns[selectedColumn] {
            kept.frame = pane.bounds
            kept.autoresizingMask = [.width, .height]
            kept.isHidden = false
        } else {
            let rootView: AnyView = if selectedColumn == 0 {
                AnyView(SyncProbeRootView(model: columnAModel, streamingBox: boxAStreaming, settledBox: boxASettled))
            } else {
                AnyView(SyncProbeRootView(model: columnBModel, streamingBox: boxBStreaming, settledBox: boxBSettled))
            }
            let column = TestFrameHostingView(rootView: rootView)
            column.frame = pane.bounds
            column.isHidden = false
            column.autoresizingMask = [.width, .height]
            pane.addSubview(column)
            coordinator.columns[selectedColumn] = column
        }
        coordinator.shown = selectedColumn
    }
}

struct NestedColumnSwitchRootView: View {
    @ObservedObject var switchModel: NestedColumnSwitchModel
    let columnAModel: SyncHostModel
    let columnBModel: SyncHostModel
    let boxAStreaming: WeakProbeBox
    let boxASettled: WeakProbeBox
    let boxBStreaming: WeakProbeBox
    let boxBSettled: WeakProbeBox

    var body: some View {
        SimulatedThreadColumns(
            selectedColumn: switchModel.selectedColumn,
            columnAModel: columnAModel,
            columnBModel: columnBModel,
            boxAStreaming: boxAStreaming,
            boxASettled: boxASettled,
            boxBStreaming: boxBStreaming,
            boxBSettled: boxBSettled
        )
        .frame(width: 300, height: 400)
    }
}

@main @MainActor enum Checks {
    static var count = 0

    static func attributedParagraph(_ text: String) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 4.5
        return NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style,
        ])
    }

    static func numberedLines(_ count: Int) -> String {
        (1...count).map { "Line \($0): multi-line layout check." }.joined(separator: "\n")
    }

    static func check(_ value: @autoclosure () -> Bool, _ label: String) {
        precondition(value(), label)
        count += 1
        print("PASS \(label)")
    }

    // Drain window-server events too: a bare run loop never delivers the occlusion
    // change that makes the audit window count as visible.
    static func pump(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let event = NSApp.nextEvent(matching: .any, until: deadline, inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
        }
    }

    static func makeHiddenWindow() -> (NSWindow, NSView) {
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 600, height: 400),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let contentView = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        contentView.wantsLayer = true
        window.contentView = contentView
        return (window, contentView)
    }

    static func sampleAttributedText() -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 4.5
        let text = [
            "First line of a finished assistant reply that must never collapse to zero height.",
            "Second line with enough prose to wrap cleanly inside a 300pt text container.",
            "Third line verifying multi-line layout height measurement and reconciliation.",
            "Fourth line ensuring the expected height is substantially greater than zero.",
        ].joined(separator: "\n")
        return NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style,
        ])
    }

    static func displayReferenceHeight(for text: NSAttributedString, width: CGFloat, in content: NSView) -> CGFloat {
        let reference = Probe()
        reference.textStorage?.setAttributedString(text)
        reference.frame = NSRect(x: 0, y: 0, width: width, height: 1000)
        content.addSubview(reference)
        defer { reference.removeFromSuperview() }
        guard let container = reference.textContainer, let layout = reference.layoutManager else {
            preconditionFailure("reference probe missing TextKit 1 stack")
        }
        precondition(
            abs(container.containerSize.width - width) <= 0.5,
            "reference display container width \(container.containerSize.width) did not track frame width \(width)"
        )
        layout.ensureLayout(for: container)
        return ceil(layout.usedRect(for: container).height)
    }

    static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()

        // 1. A measurement at another width never outlives the next draw, frame change or tick.
        do {
            let (window, content) = makeHiddenWindow()
            let probe = Probe()
            probe.setMeasuredText(sampleAttributedText())
            let exact = probe.height(forWidth: 300)
            check(exact > 20, "(1) sample text measures multi-line height")
            probe.frame = NSRect(x: 0, y: 0, width: 300, height: exact)
            content.addSubview(probe)
            pump(0.05)

            let layout = probe.layoutManager!
            let container = probe.textContainer!
            layout.ensureLayout(for: container)
            let containerWidthBefore = container.containerSize.width
            let frameBefore = probe.frame
            let unlaidBefore = layout.firstUnlaidCharacterIndex()
            check(abs(containerWidthBefore - 300) <= 0.5, "(1) display container width tracks 300pt frame")
            check(unlaidBefore == probe.textStorage!.length, "(1) initial ensureLayout laid out full storage")

            let h150 = probe.height(forWidth: 150)
            let h600 = probe.height(forWidth: 600)
            let h301 = probe.height(forWidth: 301)
            check(h150 > h600 && h301 > 0, "(1) off-width probes return distinct valid heights")
            check(probe.frame == frameBefore, "(1) display frame unchanged after probes")
            probe.viewWillDraw()
            check(abs(container.containerSize.width - 300) <= 0.5, "(1) viewWillDraw restores the shown width")
            // An uncached width (150 is cached above, and a cache hit touches nothing).
            _ = probe.height(forWidth: 170)
            check(abs(container.containerSize.width - 170) <= 0.5, "(1) a probe may leave the measured width until the next tick")
            pump(0.05)
            check(abs(container.containerSize.width - 300) <= 0.5, "(1) the next tick restores the shown width")
            layout.ensureLayout(for: container)
            check(
                abs(ceil(layout.usedRect(for: container).height) - exact) <= 0.5,
                "(1) restored layout matches the frame height"
            )
            check(probe.frame == frameBefore, "(1) display frame unchanged after restore")
            _ = unlaidBefore
            check(!window.isVisible, "(1) window stays hidden")
            probe.removeFromSuperview()
        }

        // 2. Equivalence between offscreen TextHeightMeasurer path and a real display Probe.
        do {
            let (window, content) = makeHiddenWindow()
            let spacedStyle = NSMutableParagraphStyle()
            spacedStyle.lineSpacing = 6.0
            spacedStyle.paragraphSpacing = 8.0

            let cases: [(String, NSAttributedString)] = [
                (
                    "english",
                    NSAttributedString(
                        string: "The quick brown fox jumps over the lazy dog repeatedly across multiple lines.\nSecond paragraph with steady prose for line breaking verification.\nThird line to confirm multi-line height.",
                        attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]
                    )
                ),
                (
                    "cjk",
                    NSAttributedString(
                        string: "第一段中文排版测试，包含全角标点符号、长句自动换行，以及中英文 mixed 混排行为。\n第二段继续验证離屏测量器与实际显示视图在窄栏和宽栏下的高度完全一致。",
                        attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]
                    )
                ),
                (
                    "emoji",
                    NSAttributedString(
                        string: "Launch 🚀✨🎉 family 👨‍👩‍👧‍👦 developer 👩🏽‍💻 flag 🇯🇵 mixed with ordinary prose so lines wrap in narrow and wide columns.\nSecond line 🧪🔥💡 trailing text.",
                        attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]
                    )
                ),
                (
                    "long-word",
                    NSAttributedString(
                        string: "Prefix supercalifragilisticexpialidocious_abcdefghijklmnopqrstuvwxyz0123456789_unbreakable_token suffix and trailing prose words.",
                        attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]
                    )
                ),
                (
                    "line-spacing",
                    NSAttributedString(
                        string: "First paragraph with explicit lineSpacing and paragraphSpacing attributes that must carry across offscreen measurement.\nSecond paragraph continuing with enough words to wrap cleanly at every tested width.",
                        attributes: [
                            .font: NSFont.systemFont(ofSize: 13),
                            .foregroundColor: NSColor.labelColor,
                            .paragraphStyle: spacedStyle,
                        ]
                    )
                ),
            ]
            let widths: [CGFloat] = [120, 300, 517.5]

            for (label, text) in cases {
                // Keep measurerProbe at frame .zero so height(forWidth:) always exercises TextHeightMeasurer.
                let measurerProbe = Probe()
                measurerProbe.setMeasuredText(text)
                for width in widths {
                    let measured = measurerProbe.height(forWidth: width)
                    let display = displayReferenceHeight(for: text, width: width, in: content)
                    check(
                        measured > 0 && abs(measured - display) <= 0.5,
                        "(2) measurer matches display for \(label) at width \(width) (measured=\(measured) display=\(display))"
                    )
                }
            }
            check(!window.isVisible, "(2) window stays hidden")
        }

        // 3. Frame sovereignty: container width follows setFrameSize, and layout never resizes frame height.
        do {
            let (window, content) = makeHiddenWindow()
            let probe = Probe()
            probe.setMeasuredText(sampleAttributedText())
            let naturalHeight = probe.height(forWidth: 450)
            check(naturalHeight > 40, "(3) natural height at 450pt is multi-line (\(naturalHeight))")

            probe.frame = NSRect(x: 0, y: 0, width: 200, height: 24)
            content.addSubview(probe)
            probe.setFrameSize(NSSize(width: 450, height: 24))
            check(
                abs(probe.textContainer!.containerSize.width - 450) <= 0.5,
                "(3) setFrameSize(450) syncs container width to 450"
            )
            probe.layoutManager!.ensureLayout(for: probe.textContainer!)
            check(
                abs(probe.frame.width - 450) <= 0.01 && abs(probe.frame.height - 24) <= 0.01,
                "(3) ensureLayout does not grow frame height (frame=\(probe.frame))"
            )

            let clippedHeight: CGFloat = 10
            check(clippedHeight < naturalHeight - 20, "(3) clipped height is strictly smaller than natural height")
            probe.setFrameSize(NSSize(width: 450, height: clippedHeight))
            probe.layoutManager!.invalidateLayout(
                forCharacterRange: NSRange(location: 0, length: probe.textStorage!.length),
                actualCharacterRange: nil
            )
            probe.layoutManager!.ensureLayout(for: probe.textContainer!)
            check(
                abs(probe.frame.width - 450) <= 0.01 && abs(probe.frame.height - clippedHeight) <= 0.01,
                "(3) relayout keeps clipped frame height unchanged (frame=\(probe.frame))"
            )

            // A width change only invalidates; layout waits for a draw or a measure, so
            // offscreen rows pay nothing while a pane is dragged.
            probe.layoutManager!.ensureLayout(for: probe.textContainer!)
            for width in stride(from: 440, through: 400, by: -1) {
                probe.setFrameSize(NSSize(width: CGFloat(width), height: clippedHeight))
            }
            check(
                abs(probe.textContainer!.containerSize.width - 400) <= 0.5
                    && probe.layoutManager!.firstUnlaidCharacterIndex() < probe.textStorage!.length,
                "(3) width changes leave layout lazy (unlaid=\(probe.layoutManager!.firstUnlaidCharacterIndex()))"
            )
            check(!window.isVisible, "(3) window stays hidden")
            probe.removeFromSuperview()
        }

        // 4. Text version reuse safety: two Probes with equal-length texts and different line counts.
        do {
            let (window, content) = makeHiddenWindow()
            let tallText = NSAttributedString(
                string: String(repeating: "a\n", count: 10),
                attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]
            )
            let flatText = NSAttributedString(
                string: String(repeating: "a ", count: 10),
                attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]
            )
            check(tallText.length == flatText.length, "(4) test strings have identical UTF-16 length (\(tallText.length))")

            let refTall = displayReferenceHeight(for: tallText, width: 200, in: content)
            let refFlat = displayReferenceHeight(for: flatText, width: 200, in: content)
            check(refTall > refFlat * 3, "(4) tall text (\(refTall)) is substantially taller than flat text (\(refFlat))")

            let probeA = Probe()
            let probeB = Probe()
            probeA.setMeasuredText(tallText)
            probeB.setMeasuredText(flatText)

            let hA1 = probeA.height(forWidth: 200)
            let hB1 = probeB.height(forWidth: 200)
            check(abs(hA1 - refTall) <= 0.5, "(4) probeA first measure at 200 matches tall height (\(hA1))")
            check(abs(hB1 - refFlat) <= 0.5, "(4) probeB first measure at 200 matches flat height (\(hB1))")

            // Alternate across 4 extra widths to evict width 200 from each Probe's 4-entry cache,
            // forcing repeated shared TextHeightMeasurer switches on equal-length storage.
            for width in [202.0, 204.0, 206.0, 208.0] as [CGFloat] {
                let hA = probeA.height(forWidth: width)
                let hB = probeB.height(forWidth: width)
                check(
                    abs(hA - refTall) <= 0.5 && abs(hB - refFlat) <= 0.5,
                    "(4) alternating probes at width \(width) stay isolated (A=\(hA) B=\(hB))"
                )
            }

            let hB2 = probeB.height(forWidth: 200)
            let hA2 = probeA.height(forWidth: 200)
            check(abs(hB2 - refFlat) <= 0.5, "(4) probeB post-eviction measure at 200 matches flat height (\(hB2))")
            check(abs(hA2 - refTall) <= 0.5, "(4) probeA post-eviction measure at 200 matches tall height (\(hA2))")

            // The measuring layout shares the storage, so a streamed append reaches it.
            let tail = NSAttributedString(
                string: "\nappended line one\nappended line two\nappended line three",
                attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]
            )
            let grown = NSMutableAttributedString(attributedString: probeB.textStorage!)
            grown.append(tail)
            probeB.textStorage?.append(tail)
            probeB.noteAppended()
            let hB3 = probeB.height(forWidth: 200)
            let refGrown = displayReferenceHeight(for: grown, width: 200, in: content)
            check(hB3 > 16 && abs(hB3 - refGrown) <= 0.5, "(4) off-width measure follows an append (\(hB3) vs \(refGrown))")
            check(!window.isVisible, "(4) window stays hidden")
        }

        // 5. Zero-height reconciliation invalidates and stops after the single 0.5s recheck.
        do {
            let (window, content) = makeHiddenWindow()
            let probe = Probe()
            probe.setMeasuredText(sampleAttributedText())
            probe.frame = NSRect(x: 0, y: 0, width: 300, height: 0)
            // Drain setMeasuredText's detached async invalidation before mounting into window.
            pump(0.05)
            probe.resetCounters()
            probe.onInvalidate = { [weak probe] in
                probe?.setFrameSize(NSSize(width: 300, height: 0))
            }
            content.addSubview(probe)
            pump(0.05)
            check(probe.invalidationCount >= 1, "(5) zero-height probe triggers invalidation after mount")
            check(probe.layoutInvalidationCount >= 1, "(5) zero-height probe triggers onInvalidateLayout after mount")

            // Mount (1) + first reconcile (1) + rechecks at 0.5 s and 2.5 s (2).
            pump(3.0)
            let countAfterRechecks = probe.invalidationCount
            let layoutCountAfterRechecks = probe.layoutInvalidationCount
            check(
                countAfterRechecks >= 1 && countAfterRechecks <= 4,
                "(5) persistent zero-height retries bounded to <= 4 (got \(countAfterRechecks))"
            )
            check(
                layoutCountAfterRechecks >= 1 && layoutCountAfterRechecks <= 4,
                "(5) persistent zero-height layout invalidations bounded to <= 4 (got \(layoutCountAfterRechecks))"
            )
            pump(1.5)
            check(
                probe.invalidationCount == countAfterRechecks,
                "(5) no further invalidations after the rechecks finish"
            )
            check(
                probe.layoutInvalidationCount == layoutCountAfterRechecks,
                "(5) no further layout invalidations after the rechecks finish"
            )
            check(!window.isVisible, "(5) window stays hidden")
            probe.onInvalidate = nil
            probe.removeFromSuperview()
        }

        // 5b. Zero-area (0x0) probe inside a 300x0 superview still reconciles via superview width.
        do {
            let (window, content) = makeHiddenWindow()
            let host = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 0))
            content.addSubview(host)

            let probe = Probe()
            probe.setMeasuredText(sampleAttributedText())
            probe.frame = .zero
            pump(0.05)
            host.addSubview(probe)
            // addSubview itself invalidates once (backing properties); count only what reconcileDisplay does.
            probe.resetCounters()
            pump(0.05)
            check(
                probe.bounds == .zero && abs(host.bounds.width - 300) <= 0.5,
                "(5b) staged 0x0 probe inside 300x0 superview"
            )
            check(
                probe.invalidationCount >= 1 && probe.layoutInvalidationCount >= 1,
                "(5b) 0x0 probe inside 300x0 superview triggers reconcile invalidation and onInvalidateLayout (invalidation=\(probe.invalidationCount) layout=\(probe.layoutInvalidationCount))"
            )
            check(!window.isVisible, "(5b) window stays hidden")
            probe.removeFromSuperview()
            host.removeFromSuperview()
        }

        // 5c. 0x0 LinkTextView inside a 0x0 superview (simulating AppKitPlatformViewHost) inside an 860x1000
        // documentView inside an 860x600 NSScrollView reconciles via TextDisplayAudit.resolveAuditWidth
        // without polluting the display textContainer's width while bounds.width == 0.
        do {
            let window = NSWindow(
                contentRect: NSRect(x: 100, y: 100, width: 860, height: 600),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            let content = NSView(frame: NSRect(x: 0, y: 0, width: 860, height: 600))
            content.wantsLayer = true
            window.contentView = content

            let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 860, height: 600))
            scrollView.hasVerticalScroller = false
            scrollView.hasHorizontalScroller = false
            let document = FlippedView(frame: NSRect(x: 0, y: 0, width: 860, height: 1000))
            scrollView.documentView = document
            content.addSubview(scrollView)

            let zeroHost = NSView(frame: NSRect(x: 20, y: 40, width: 0, height: 0))
            document.addSubview(zeroHost)

            let probe = Probe()
            probe.setMeasuredText(sampleAttributedText())
            probe.frame = .zero
            pump(0.05)

            zeroHost.addSubview(probe)
            // addSubview itself invalidates once (backing properties); count only what reconcileDisplay does.
            probe.resetCounters()
            let sizedAncestor = TextDisplayAudit.firstSizedAncestor(of: probe)
            let resolvedWidth = TextDisplayAudit.resolveAuditWidth(for: probe)
            check(
                probe.bounds == .zero
                    && zeroHost.bounds == .zero
                    && sizedAncestor != nil
                    && sizedAncestor !== probe
                    && sizedAncestor !== zeroHost
                    && resolvedWidth > 0,
                "(5c) staged 0x0 probe in 0x0 superview resolves sized ancestor width (resolved=\(resolvedWidth))"
            )

            pump(0.05)
            let containerWidthWhileZero = probe.textContainer!.containerSize.width
            check(
                probe.invalidationCount >= 1 && probe.layoutInvalidationCount >= 1,
                "(5c) reconcileDisplay penetrates 0x0 superview and triggers onInvalidateLayout (invalidation=\(probe.invalidationCount) layout=\(probe.layoutInvalidationCount))"
            )
            check(
                probe.bounds.width == 0
                    && containerWidthWhileZero <= 0.5
                    && abs(containerWidthWhileZero - 820) > 0.5
                    && abs(containerWidthWhileZero - resolvedWidth) > 0.5,
                "(5c) display textContainer width stays unpolluted while bounds.width == 0 (containerW=\(containerWidthWhileZero) resolved=\(resolvedWidth))"
            )

            // Verify recovery once SwiftUI responds to onInvalidateLayout with a real 820pt frame.
            let expected820 = displayReferenceHeight(for: sampleAttributedText(), width: 820, in: content)
            zeroHost.frame = NSRect(x: 20, y: 40, width: 820, height: expected820)
            probe.frame = NSRect(x: 0, y: 0, width: 820, height: expected820)
            pump(0.05)
            check(
                abs(probe.textContainer!.containerSize.width - 820) <= 0.5,
                "(5c) display textContainer width tracks 820pt after recovery"
            )
            check(!window.isVisible, "(5c) window stays hidden")
            probe.removeFromSuperview()
            zeroHost.removeFromSuperview()
            scrollView.removeFromSuperview()
        }

        // 6. Exact-height probe produces no invalidation.
        do {
            let (window, content) = makeHiddenWindow()
            let probe = Probe()
            probe.setMeasuredText(sampleAttributedText())
            let exact = probe.height(forWidth: 300)
            probe.frame = NSRect(x: 0, y: 0, width: 300, height: exact)
            pump(0.05)
            // addSubview itself invalidates once (backing properties); count only what follows.
            content.addSubview(probe)
            probe.resetCounters()
            pump(0.6)
            check(probe.invalidationCount == 0, "(6) exact-height probe gets no invalidation over 0.6s")
            check(!window.isVisible, "(6) window stays hidden")
            probe.removeFromSuperview()
        }

        // 7. Hidden ancestor suppresses reconciliation until unhidden.
        do {
            let (window, content) = makeHiddenWindow()
            let parent = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
            parent.isHidden = true
            content.addSubview(parent)

            let probe = Probe()
            probe.setMeasuredText(sampleAttributedText())
            probe.frame = NSRect(x: 0, y: 0, width: 300, height: 0)
            pump(0.05)
            // addSubview itself invalidates once (backing properties); count only what follows.
            parent.addSubview(probe)
            probe.resetCounters()
            pump(0.6)
            check(probe.invalidationCount == 0, "(7) hidden ancestor suppresses zero-height invalidation")

            parent.isHidden = false
            pump(0.05)
            check(probe.invalidationCount >= 1, "(7) unhiding ancestor triggers zero-height invalidation")
            check(!window.isVisible, "(7) window stays hidden")
            probe.removeFromSuperview()
        }

        // 8. DEBUG flag debugHeightHealDisabled suppresses height reconciliation.
        do {
            let (window, content) = makeHiddenWindow()
            Probe.debugHeightHealDisabled = true
            defer { Probe.debugHeightHealDisabled = false }

            let probe = Probe()
            probe.setMeasuredText(sampleAttributedText())
            probe.frame = NSRect(x: 0, y: 0, width: 300, height: 0)
            pump(0.05)
            // addSubview itself invalidates once (backing properties); count only what follows.
            content.addSubview(probe)
            probe.resetCounters()
            pump(0.6)
            check(probe.invalidationCount == 0, "(8) debugHeightHealDisabled suppresses height reconciliation")
            check(!window.isVisible, "(8) window stays hidden")
            probe.removeFromSuperview()
        }

        // 9. TextDisplayAudit checks in a small visible borderless window.
        do {
            let visibleFrame = NSScreen.main?.visibleFrame
                ?? NSScreen.screens.first?.visibleFrame
                ?? NSRect(x: 100, y: 100, width: 800, height: 600)
            let auditWindow = NSWindow(
                contentRect: NSRect(
                    x: visibleFrame.minX + 40,
                    y: visibleFrame.minY + 40,
                    width: 200,
                    height: 200
                ),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            auditWindow.isReleasedWhenClosed = false
            auditWindow.level = .floating
            let auditContent = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
            auditContent.wantsLayer = true
            auditWindow.contentView = auditContent
            auditWindow.orderFrontRegardless()
            defer {
                auditWindow.orderOut(nil)
                auditWindow.close()
            }

            let deadline = Date().addingTimeInterval(2.0)
            while !auditWindow.occlusionState.contains(.visible), Date() < deadline {
                pump(0.05)
            }
            check(
                auditWindow.occlusionState.contains(.visible),
                "(9) audit window reached visible occlusionState (requires an active GUI session; timed out after 2s)"
            )

            func mountAuditProbe(text: NSAttributedString) -> Probe {
                let probe = Probe()
                probe.setMeasuredText(text)
                let exact = probe.height(forWidth: 180)
                precondition(exact > 0 && exact <= 160, "audit sample height \(exact) must fit inside 200x200 window")
                probe.frame = NSRect(x: 10, y: 10, width: 180, height: exact)
                auditContent.addSubview(probe)
                auditContent.layoutSubtreeIfNeeded()
                probe.layoutManager?.ensureLayout(for: probe.textContainer!)
                precondition(!probe.visibleRect.isEmpty, "mounted audit probe must have non-empty visibleRect")
                return probe
            }

            let opaqueColor = NSColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1.0)
            let clearColor = NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.0)
            let shortBody = "Audit visibility check line one.\nAudit visibility check line two."

            // (7b) Transparent ancestor (alphaValue == 0) defers TextDisplayAudit until rechecks exhaust.
            do {
                let normalText = NSAttributedString(
                    string: shortBody,
                    attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: opaqueColor]
                )

                // Transient alphaValue == 0 recovers before the 0.5s recheck -> settles with zero fault.
                let ancestor = TrackingHostView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
                ancestor.alphaValue = 0
                auditContent.addSubview(ancestor)
                defer { ancestor.removeFromSuperview() }

                let probe = Probe()
                probe.setMeasuredText(normalText)
                let exact = probe.height(forWidth: 180)
                precondition(exact > 0 && exact <= 160, "(7b) sample height \(exact) must fit inside 200x200 window")
                probe.frame = NSRect(x: 10, y: 10, width: 180, height: exact)
                pump(0.05)
                ancestor.addSubview(probe)
                defer { probe.removeFromSuperview() }
                auditContent.layoutSubtreeIfNeeded()
                probe.resetCounters()
                ancestor.needsLayoutCount = 0

                pump(0.05)
                check(
                    ancestor.needsLayoutCount == 0,
                    "(7b) alpha=0 ancestor defers TextDisplayAudit fault at t=0 (needsLayout=\(ancestor.needsLayoutCount))"
                )

                ancestor.alphaValue = 1.0
                probe.resetCounters()
                ancestor.needsLayoutCount = 0
                pump(0.7)
                check(
                    probe.markedNeedsDisplay,
                    "(7b) scheduled 0.5s recheck fired after alpha=0 mount"
                )
                check(
                    ancestor.needsLayoutCount == 0 && !TextDisplayAudit.audit(probe, reason: "audit_alpha_recovered"),
                    "(7b) recovering alpha=1 before 0.5s recheck settles with zero audit fault"
                )
                probe.resetCounters()
                pump(2.2)
                check(
                    !probe.markedNeedsDisplay,
                    "(7b) no further recheck fires after alpha=1 settles"
                )
            }
            do {
                let normalText = NSAttributedString(
                    string: shortBody,
                    attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: opaqueColor]
                )

                // Persistent alphaValue == 0 past both rechecks (3.0s) -> TextDisplayAudit reports fault.
                let ancestor = TrackingHostView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
                ancestor.alphaValue = 0
                auditContent.addSubview(ancestor)
                defer { ancestor.removeFromSuperview() }

                let probe = Probe()
                probe.setMeasuredText(normalText)
                let exact = probe.height(forWidth: 180)
                probe.frame = NSRect(x: 10, y: 10, width: 180, height: exact)
                pump(0.05)
                ancestor.addSubview(probe)
                defer { probe.removeFromSuperview() }
                auditContent.layoutSubtreeIfNeeded()
                probe.resetCounters()
                ancestor.needsLayoutCount = 0

                pump(0.05)
                check(
                    ancestor.needsLayoutCount == 0,
                    "(7b) persistent alpha=0 defers TextDisplayAudit at t=0"
                )
                pump(3.0)
                check(
                    ancestor.needsLayoutCount >= 1 && TextDisplayAudit.audit(probe, reason: "audit_alpha_persisted"),
                    "(7b) persistent alpha=0 past both rechecks triggers TextDisplayAudit fault (needsLayout=\(ancestor.needsLayoutCount))"
                )
            }

            // (9a) Normal opaque text -> audit returns false.
            do {
                let normalText = NSAttributedString(
                    string: shortBody,
                    attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: opaqueColor]
                )
                let probe = mountAuditProbe(text: normalText)
                defer { probe.removeFromSuperview() }
                check(!TextDisplayAudit.audit(probe, reason: "audit_normal"), "(9a) normal text audit returns false")
            }

            // (9b) Storage foreground alpha 0 everywhere -> audit returns true.
            do {
                let transparentText = NSAttributedString(
                    string: shortBody,
                    attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: clearColor]
                )
                let probe = mountAuditProbe(text: transparentText)
                defer { probe.removeFromSuperview() }
                check(
                    TextDisplayAudit.audit(probe, reason: "audit_storage_alpha0"),
                    "(9b) all-transparent storage foreground returns true"
                )
            }

            // (9c) Only trailing characters have temporary alpha 0, rest opaque -> audit returns false.
            do {
                let normalText = NSAttributedString(
                    string: shortBody,
                    attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: opaqueColor]
                )
                let probe = mountAuditProbe(text: normalText)
                defer { probe.removeFromSuperview() }
                let length = probe.textStorage!.length
                let tailLength = min(8, max(1, length / 4))
                let tailRange = NSRange(location: length - tailLength, length: tailLength)
                probe.layoutManager!.addTemporaryAttribute(
                    .foregroundColor,
                    value: clearColor,
                    forCharacterRange: tailRange
                )
                check(
                    !TextDisplayAudit.audit(probe, reason: "audit_partial_temp_alpha0"),
                    "(9c) trailing temporary alpha 0 with opaque prefix returns false"
                )
            }

            // (9d) All characters temporary alpha 0 with textFading: true -> audit returns false.
            do {
                let normalText = NSAttributedString(
                    string: shortBody,
                    attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: opaqueColor]
                )
                let probe = mountAuditProbe(text: normalText)
                defer { probe.removeFromSuperview() }
                let fullRange = NSRange(location: 0, length: probe.textStorage!.length)
                probe.layoutManager!.addTemporaryAttribute(
                    .foregroundColor,
                    value: clearColor,
                    forCharacterRange: fullRange
                )
                check(
                    !TextDisplayAudit.audit(probe, reason: "audit_full_temp_fading", textFading: true),
                    "(9d) full temporary alpha 0 with textFading=true returns false"
                )
                check(
                    TextDisplayAudit.audit(probe, reason: "audit_full_temp_settled", textFading: false),
                    "(9d) full temporary alpha 0 with textFading=false returns true"
                )
            }

            // (9e) Container width diverges from bounds width -> audit returns true.
            do {
                let normalText = NSAttributedString(
                    string: shortBody,
                    attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: opaqueColor]
                )
                // LinkTextView pulls its container back to its width in setFrameSize, so the
                // mismatch is staged on a plain NSTextView (the audit takes any NSTextView).
                let plain = NSTextView(frame: NSRect(x: 10, y: 10, width: 180, height: 40))
                plain.isVerticallyResizable = false
                plain.textContainerInset = NSSize.zero
                plain.textContainer!.lineFragmentPadding = 0
                plain.textContainer!.widthTracksTextView = false
                plain.textStorage!.setAttributedString(normalText)
                auditContent.addSubview(plain)
                defer { plain.removeFromSuperview() }
                plain.textContainer!.containerSize = NSSize(width: 90, height: CGFloat.greatestFiniteMagnitude)
                check(
                    abs(plain.textContainer!.containerSize.width - 90) <= 0.5 && !plain.visibleRect.isEmpty,
                    "(9e) staged container width mismatch holds"
                )
                check(
                    TextDisplayAudit.audit(plain, reason: "audit_container_width"),
                    "(9e) mismatched container width returns true"
                )
            }

            // (9f) Zero-height probe with non-empty text inside a visible host -> audit returns true (zero_height).
            do {
                let normalText = NSAttributedString(
                    string: shortBody,
                    attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: opaqueColor]
                )
                let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
                auditContent.addSubview(host)
                defer { host.removeFromSuperview() }

                let probe = Probe()
                probe.setMeasuredText(normalText)
                probe.frame = NSRect(x: 10, y: 10, width: 180, height: 0)
                host.addSubview(probe)
                defer { probe.removeFromSuperview() }
                auditContent.layoutSubtreeIfNeeded()
                check(
                    probe.bounds.width == 180 && probe.bounds.height == 0 && (probe.textStorage?.length ?? 0) > 0,
                    "(9f) staged zero-height probe with non-empty textStorage"
                )
                check(
                    TextDisplayAudit.audit(probe, reason: "audit_zero_height"),
                    "(9f) zero-height probe in visible host returns true"
                )
            }

            // (9g) Positive-height probe scrolled completely below documentVisibleRect -> audit returns false even with clipsToBounds == false.
            do {
                let normalText = NSAttributedString(
                    string: shortBody,
                    attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: opaqueColor]
                )
                let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 150))
                scrollView.hasVerticalScroller = false
                scrollView.hasHorizontalScroller = false
                let document = FlippedView(frame: NSRect(x: 0, y: 0, width: 200, height: 800))
                document.clipsToBounds = false
                scrollView.documentView = document
                auditContent.addSubview(scrollView)
                defer { scrollView.removeFromSuperview() }

                let probe = Probe()
                probe.setMeasuredText(normalText)
                let exact = probe.height(forWidth: 180)
                precondition(exact > 16, "(9g) sample text must measure taller than 16pt (got \(exact))")
                // Deliberately mismatched positive height so skipping the bounds clip would trigger height_mismatch.
                probe.frame = NSRect(x: 10, y: 500, width: 180, height: 8)
                probe.clipsToBounds = false
                document.addSubview(probe)
                defer { probe.removeFromSuperview() }
                scrollView.contentView.scroll(to: .zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
                auditContent.layoutSubtreeIfNeeded()
                probe.layoutManager?.ensureLayout(for: probe.textContainer!)
                check(
                    !scrollView.documentVisibleRect.intersects(probe.frame)
                        && !probe.clipsToBounds
                        && probe.bounds.height > 0,
                    "(9g) staged positive-height unclipped probe below documentVisibleRect"
                )
                check(
                    !TextDisplayAudit.audit(probe, reason: "audit_offscreen_scroll"),
                    "(9g) offscreen scrolled probe returns false even with clipsToBounds == false"
                )
            }

            // (9h) Nested 0x0 in 0x0 superview viewport gating (in-viewport -> zero_height, off-viewport -> false)
            // and 820x0 superview clipping an 820x60 LinkTextView -> outside_host.
            do {
                let normalText = NSAttributedString(
                    string: shortBody,
                    attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: opaqueColor]
                )
                auditWindow.setContentSize(NSSize(width: 880, height: 240))
                auditContent.frame = NSRect(x: 0, y: 0, width: 880, height: 240)
                if !auditWindow.occlusionState.contains(.visible) {
                    pump(0.05)
                }

                let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 860, height: 220))
                scrollView.hasVerticalScroller = false
                scrollView.hasHorizontalScroller = false
                let document = FlippedView(frame: NSRect(x: 0, y: 0, width: 860, height: 3000))
                document.clipsToBounds = false
                scrollView.documentView = document
                auditContent.addSubview(scrollView)
                defer { scrollView.removeFromSuperview() }
                scrollView.contentView.scroll(to: .zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)

                // In-viewport (y=40) 0x0 probe in 0x0 superview -> detects zero_height.
                let inViewportHost = NSView(frame: NSRect(x: 20, y: 40, width: 0, height: 0))
                document.addSubview(inViewportHost)
                defer { inViewportHost.removeFromSuperview() }
                let inViewportProbe = Probe()
                inViewportProbe.setMeasuredText(normalText)
                inViewportProbe.frame = .zero
                inViewportHost.addSubview(inViewportProbe)
                defer { inViewportProbe.removeFromSuperview() }

                // Off-viewport (y=2400) 0x0 probe in 0x0 superview -> returns false (no false positive).
                let offViewportHost = NSView(frame: NSRect(x: 20, y: 2400, width: 0, height: 0))
                document.addSubview(offViewportHost)
                defer { offViewportHost.removeFromSuperview() }
                let offViewportProbe = Probe()
                offViewportProbe.setMeasuredText(normalText)
                offViewportProbe.frame = .zero
                offViewportHost.addSubview(offViewportProbe)
                defer { offViewportProbe.removeFromSuperview() }

                // 820x0 superview clipping an 820x60 LinkTextView -> detects outside_host.
                let clippedHost = NSView(frame: NSRect(x: 20, y: 40, width: 820, height: 0))
                clippedHost.clipsToBounds = true
                document.addSubview(clippedHost)
                defer { clippedHost.removeFromSuperview() }
                let clippedProbe = Probe()
                clippedProbe.setMeasuredText(normalText)
                clippedProbe.frame = NSRect(x: 0, y: 0, width: 820, height: 60)
                clippedHost.addSubview(clippedProbe)
                defer { clippedProbe.removeFromSuperview() }

                auditContent.layoutSubtreeIfNeeded()
                check(
                    inViewportProbe.bounds == .zero
                        && inViewportHost.bounds == .zero
                        && TextDisplayAudit.resolveAuditWidth(for: inViewportProbe) > 0,
                    "(9h) staged in-viewport (y=40) 0x0 probe in 0x0 superview"
                )
                check(
                    TextDisplayAudit.audit(inViewportProbe, reason: "audit_zero_in_zero_in_viewport"),
                    "(9h) in-viewport (y=40) 0x0 in 0x0 superview detects zero_height"
                )
                check(
                    offViewportProbe.bounds == .zero && offViewportHost.bounds == .zero,
                    "(9h) staged off-viewport (y=2400) 0x0 probe in 0x0 superview"
                )
                check(
                    !TextDisplayAudit.audit(offViewportProbe, reason: "audit_zero_in_zero_off_viewport"),
                    "(9h) off-viewport (y=2400) 0x0 in 0x0 superview returns false without false positive"
                )
                check(
                    abs(clippedHost.bounds.width - 820) <= 0.5
                        && clippedHost.bounds.height == 0
                        && abs(clippedProbe.bounds.width - 820) <= 0.5
                        && abs(clippedProbe.bounds.height - 60) <= 0.5
                        && clippedProbe.visibleRect.isEmpty,
                    "(9h) staged 820x0 clipping superview hiding 820x60 LinkTextView"
                )
                check(
                    TextDisplayAudit.audit(clippedProbe, reason: "audit_zero_height_host_clipping"),
                    "(9h) 820x0 superview clipping 820x60 LinkTextView detects outside_host"
                )
            }

            // (9i) 820x0 clipping grandparent wrapping 820x60 direct parent wrapping 820x60 Probe:
            // TextDisplayAudit.audit detects outside_host and reconcileDisplay triggers onInvalidateLayout.
            do {
                let exact60Style = NSMutableParagraphStyle()
                exact60Style.minimumLineHeight = 60
                exact60Style.maximumLineHeight = 60
                exact60Style.lineSpacing = 0
                let exact60Text = NSAttributedString(
                    string: "Grandparent zero-height clipping audit check.",
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 13),
                        .foregroundColor: opaqueColor,
                        .paragraphStyle: exact60Style,
                    ]
                )
                auditWindow.setContentSize(NSSize(width: 880, height: 240))
                auditContent.frame = NSRect(x: 0, y: 0, width: 880, height: 240)
                if !auditWindow.occlusionState.contains(.visible) {
                    pump(0.05)
                }

                let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 860, height: 220))
                scrollView.hasVerticalScroller = false
                scrollView.hasHorizontalScroller = false
                let document = FlippedView(frame: NSRect(x: 0, y: 0, width: 860, height: 3000))
                document.clipsToBounds = false
                scrollView.documentView = document
                auditContent.addSubview(scrollView)
                defer { scrollView.removeFromSuperview() }
                scrollView.contentView.scroll(to: .zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)

                let grandparent = NSView(frame: NSRect(x: 20, y: 40, width: 820, height: 0))
                grandparent.clipsToBounds = true
                document.addSubview(grandparent)
                defer { grandparent.removeFromSuperview() }

                let parent = NSView(frame: NSRect(x: 0, y: 0, width: 820, height: 60))
                grandparent.addSubview(parent)
                defer { parent.removeFromSuperview() }

                let clippedProbe = Probe()
                clippedProbe.setMeasuredText(exact60Text)
                clippedProbe.frame = NSRect(x: 0, y: 0, width: 820, height: 60)
                pump(0.05)

                parent.addSubview(clippedProbe)
                defer { clippedProbe.removeFromSuperview() }
                clippedProbe.resetCounters()
                auditContent.layoutSubtreeIfNeeded()

                check(
                    abs(grandparent.bounds.width - 820) <= 0.5
                        && grandparent.bounds.height == 0
                        && grandparent.clipsToBounds
                        && abs(parent.bounds.width - 820) <= 0.5
                        && abs(parent.bounds.height - 60) <= 0.5
                        && abs(clippedProbe.bounds.width - 820) <= 0.5
                        && abs(clippedProbe.bounds.height - 60) <= 0.5
                        && clippedProbe.visibleRect.isEmpty,
                    "(9i) staged 820x0 clipping grandparent > 820x60 parent > 820x60 Probe"
                )
                check(
                    TextDisplayAudit.audit(clippedProbe, reason: "audit_zero_height_grandparent_clipping"),
                    "(9i) 820x0 clipping grandparent detects outside_host"
                )
                pump(0.05)
                check(
                    clippedProbe.layoutInvalidationCount >= 1,
                    "(9i) reconcileDisplay triggers onInvalidateLayout under 820x0 clipping grandparent (layout=\(clippedProbe.layoutInvalidationCount))"
                )
            }
        }

        // 10. SwiftUI NSHostingView synchronous representable mount, streaming growth, and hidden-column fold/unhide.
        do {
            let (window, content) = makeHiddenWindow()
            let oneLine = numberedLines(1)
            let fourLines = numberedLines(4)
            let eightLines = numberedLines(8)
            let expected1 = displayReferenceHeight(for: attributedParagraph(oneLine), width: 300, in: content)
            let expected4 = displayReferenceHeight(for: attributedParagraph(fourLines), width: 300, in: content)
            let expected8 = displayReferenceHeight(for: attributedParagraph(eightLines), width: 300, in: content)
            check(
                expected4 > expected1 * 2 && expected8 > expected4 * 1.5 && expected8 < 360,
                "(10) reference heights are distinct multi-line values (1L=\(expected1) 4L=\(expected4) 8L=\(expected8))"
            )

            let model = SyncHostModel(text: fourLines)
            let streamingBox = WeakProbeBox()
            let settledBox = WeakProbeBox()
            let host = NSHostingView(
                rootView: SyncProbeRootView(
                    model: model,
                    streamingBox: streamingBox,
                    settledBox: settledBox
                )
            )
            host.sizingOptions = []
            host.frame = NSRect(x: 0, y: 0, width: 300, height: 400)
            content.addSubview(host)
            defer { host.removeFromSuperview() }

            // Initial 4-line mount.
            host.layoutSubtreeIfNeeded()
            pump(0.1)
            guard let streamingProbe = streamingBox.value else {
                preconditionFailure("(10) streaming Probe was not mounted")
            }
            check(
                streamingProbe.bounds.height > expected1 + 10
                    && abs(streamingProbe.bounds.height - expected4) <= 0.5,
                "(10) initial 4-line mount yields exact multi-line height (bounds=\(streamingProbe.bounds.height) expected=\(expected4))"
            )

            // Streaming growth to 8 lines.
            model.text = eightLines
            pump(0.1)
            host.layoutSubtreeIfNeeded()
            pump(0.1)
            check(
                streamingBox.value === streamingProbe
                    && streamingProbe.bounds.height > expected4 + 10
                    && abs(streamingProbe.bounds.height - expected8) <= 0.5,
                "(10) streaming growth to 8 lines yields exact height (bounds=\(streamingProbe.bounds.height) expected=\(expected8))"
            )

            // Hidden-column fold/unhide across streaming -> settled branch swap.
            host.isHidden = true
            model.settled = true
            pump(0.05)
            host.layoutSubtreeIfNeeded()
            host.isHidden = false
            host.layoutSubtreeIfNeeded()
            pump(0.1)
            guard let settledProbe = settledBox.value else {
                preconditionFailure("(10) settled Probe was not mounted after branch swap")
            }
            check(
                settledProbe !== streamingProbe
                    && settledProbe.bounds.height > expected1 + 10
                    && abs(settledProbe.bounds.height - expected8) <= 0.5,
                "(10) hidden-column fold/unhide branch swap yields exact 8-line height (bounds=\(settledProbe.bounds.height) expected=\(expected8))"
            )
            check(!window.isVisible, "(10) window stays hidden")
        }

        // 11. Nested NSHostingView simulated column switch recovers exact heights without reentrant layout or exceptions.
        do {
            let (window, content) = makeHiddenWindow()
            window.autorecalculatesKeyViewLoop = true
            let fourLines = numberedLines(4)
            let eightLines = numberedLines(8)
            let expected4 = displayReferenceHeight(for: attributedParagraph(fourLines), width: 300, in: content)
            let expected8 = displayReferenceHeight(for: attributedParagraph(eightLines), width: 300, in: content)

            let switchModel = NestedColumnSwitchModel()
            let columnAModel = SyncHostModel(text: fourLines)
            let columnBModel = SyncHostModel(text: eightLines)
            let boxAStreaming = WeakProbeBox()
            let boxASettled = WeakProbeBox()
            let boxBStreaming = WeakProbeBox()
            let boxBSettled = WeakProbeBox()

            TestFrameHostingView.resetLayoutReentryCount()
            let outerHost = TestFrameHostingView(
                rootView: AnyView(
                    NestedColumnSwitchRootView(
                        switchModel: switchModel,
                        columnAModel: columnAModel,
                        columnBModel: columnBModel,
                        boxAStreaming: boxAStreaming,
                        boxASettled: boxASettled,
                        boxBStreaming: boxBStreaming,
                        boxBSettled: boxBSettled
                    )
                )
            )
            outerHost.frame = NSRect(x: 0, y: 0, width: 300, height: 400)
            content.addSubview(outerHost)
            defer { outerHost.removeFromSuperview() }

            window.layoutIfNeeded()
            pump(0.1)
            window.layoutIfNeeded()
            guard let probeA = boxAStreaming.value else {
                preconditionFailure("(11) column A Probe was not mounted")
            }
            check(
                abs(probeA.bounds.height - expected4) <= 0.5,
                "(11) initial column A mount yields exact 4-line height (bounds=\(probeA.bounds.height) expected=\(expected4))"
            )

            // Switch to column B (8 lines) without synchronous layoutSubtreeIfNeeded inside updateNSView.
            switchModel.selectedColumn = 1
            pump(0.05)
            window.layoutIfNeeded()
            pump(0.1)
            window.layoutIfNeeded()
            guard let probeB = boxBStreaming.value else {
                preconditionFailure("(11) column B Probe was not mounted after switch")
            }
            check(
                abs(probeB.bounds.height - expected8) <= 0.5,
                "(11) switched column B yields exact 8-line height (bounds=\(probeB.bounds.height) expected=\(expected8))"
            )

            // Update hidden column A (fold/settle to 8 lines), then switch back to column A.
            columnAModel.text = eightLines
            columnAModel.settled = true
            pump(0.05)
            window.layoutIfNeeded()
            switchModel.selectedColumn = 0
            pump(0.05)
            window.layoutIfNeeded()
            pump(0.1)
            window.layoutIfNeeded()
            guard let settledA = boxASettled.value else {
                preconditionFailure("(11) column A settled Probe was not mounted after switching back")
            }
            check(
                settledA !== probeA && abs(settledA.bounds.height - expected8) <= 0.5,
                "(11) returning to column A recovers exact settled 8-line height (bounds=\(settledA.bounds.height) expected=\(expected8))"
            )

            // Switch back to column B and verify height remains exact with zero nested/reentrant host layouts.
            switchModel.selectedColumn = 1
            pump(0.05)
            window.layoutIfNeeded()
            pump(0.1)
            window.layoutIfNeeded()
            check(
                abs(probeB.bounds.height - expected8) <= 0.5,
                "(11) returning to column B preserves exact 8-line height (bounds=\(probeB.bounds.height) expected=\(expected8))"
            )
            let zeroKeyProbe = Probe()
            zeroKeyProbe.setMeasuredText(attributedParagraph(fourLines))
            zeroKeyProbe.frame = .zero
            content.addSubview(zeroKeyProbe)
            check(
                !zeroKeyProbe.canBecomeKeyView,
                "(11) 0x0 unlaid paragraph stays out of key-view loop"
            )
            zeroKeyProbe.removeFromSuperview()
            let composer = NSTextView(frame: NSRect(x: 0, y: 360, width: 300, height: 24))
            composer.isEditable = true
            composer.isSelectable = true
            composer.string = "Composer"
            content.addSubview(composer)
            defer { composer.removeFromSuperview() }
            window.recalculateKeyViewLoop()
            _ = window.makeFirstResponder(composer)
            window.selectKeyView(following: composer)
            check(
                probeB.canBecomeKeyView && window.firstResponder === probeB,
                "(11) laid-out paragraph remains reachable via Tab key-view loop"
            )
            check(
                TestFrameHostingView.nestedOrReentrantLayoutCount == 0,
                "(11) nested NSHostingView column switches and Tab key-view loop trigger zero nested/reentrant host layouts (count=\(TestFrameHostingView.nestedOrReentrantLayoutCount))"
            )
            check(!window.isVisible, "(11) window stays hidden")
        }

        // 12. ProseTextLayout pure SwiftUI sizing returns finite non-negative widths and >20pt heights
        // across zero, unspecified, infinity, and 300pt proposals, matching displayReferenceHeight at 300pt.
        do {
            let (window, content) = makeHiddenWindow()
            let text = sampleAttributedText()
            let expected300 = displayReferenceHeight(for: text, width: 300, in: content)
            check(expected300 > 20, "(12) displayReferenceHeight at 300pt is multi-line (\(expected300))")

            let box = ProseLayoutResultBox()
            let layout = __PROSE_TEXT_LAYOUT_INIT__
            let host = NSHostingView(
                rootView: ProseTextLayoutProbe(inner: layout, box: box) {
                    Color.clear
                }
                .frame(width: 300, height: 400)
            )
            host.sizingOptions = []
            host.frame = NSRect(x: 0, y: 0, width: 300, height: 400)
            content.addSubview(host)
            defer { host.removeFromSuperview() }

            host.layoutSubtreeIfNeeded()
            pump(0.05)
            check(box.measured, "(12) ProseTextLayoutProbe executed sizeThatFits")

            let cases: [(String, CGSize)] = [
                ("zero", box.zero),
                ("unspecified", box.unspecified),
                ("infinity", box.infinity),
                ("width=300", box.width300),
            ]
            for (label, size) in cases {
                check(
                    size.width.isFinite && size.width >= 0,
                    "(12) ProseTextLayout \(label) returns finite non-negative width (width=\(size.width))"
                )
                check(
                    size.height.isFinite && size.height > 20,
                    "(12) ProseTextLayout \(label) returns height > 20 (height=\(size.height))"
                )
            }
            check(
                abs(box.width300.height - expected300) <= 0.5,
                "(12) ProseTextLayout 300pt height matches displayReferenceHeight within 0.5pt (got=\(box.width300.height) expected=\(expected300))"
            )
            check(!window.isVisible, "(12) window stays hidden")
        }

        print("\(count) text display invariant checks passed.")
    }
}
'''

swift = swift.replace("__PROSE_TEXT_LAYOUT_INIT__", prose_text_layout_init_expr, 1)

with tempfile.TemporaryDirectory(prefix="tivano-text-height-heal-") as directory:
    source = Path(directory) / "checks.swift"
    binary = Path(directory) / "checks"
    source.write_text(swift)
    subprocess.run(
        ["xcrun", "swiftc", "-DDEBUG", "-parse-as-library", str(source), "-o", str(binary)],
        check=True,
    )
    subprocess.run([str(binary)], check=True)
