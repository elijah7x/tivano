#!/usr/bin/env python3
r"""Offline check for blue Liquid Glass AppIcon sets, AppIconChoice assets, Dock icon switching, Icon\r self-heal, and synchronous launch application."""
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

THEME_STYLE = ROOT / 'Tivano/UI/Theme/ThemeStyle.swift'
APP_ICON_CHOICE = ROOT / 'Tivano/UI/Theme/AppIconChoice.swift'
APP_ICON_MANAGER = ROOT / 'Tivano/App/AppIconManager.swift'
APP_DELEGATE = ROOT / 'Tivano/App/AppDelegate.swift'
APP_SETTINGS = ROOT / 'Tivano/App/AppSettings.swift'
ASSETS_ROOT = ROOT / 'Tivano/Resources/Assets.xcassets'

ICON_ASSETS = (
    ('AppIconChoiceLiquidGlass', 'AppIconChoiceLiquidGlass.imageset'),
    ('AppIconChoiceTexture', 'AppIconChoiceTexture.imageset'),
    ('AppIconChoiceCreation', 'AppIconChoiceCreation.imageset'),
)

APP_ICON_SETS = (
    ('AppIcon', 'AppIcon.appiconset'),
    ('AppIconDev', 'AppIconDev.appiconset'),
    ('AppIconPreview', 'AppIconPreview.appiconset'),
)


def fail(message: str) -> None:
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def extract_braced_block(source: str, header: str, label: str, include_header: bool) -> str:
    idx = source.find(header)
    if idx < 0:
        fail(f'missing marker {header!r} in {label}')
    if source.find(header, idx + len(header)) >= 0:
        fail(f'ambiguous marker {header!r} in {label}')
    brace_start = source.find('{', idx + len(header) - 1)
    if brace_start < 0:
        fail(f'missing opening brace after {header!r} in {label}')
    depth = 0
    for pos in range(brace_start, len(source)):
        ch = source[pos]
        if ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                if include_header:
                    return source[idx:pos + 1]
                return source[brace_start + 1:pos]
    fail(f'unbalanced braces for {header!r} in {label}')
    return ''


def require_contains(source: str, needle: str, label: str) -> None:
    if needle not in source:
        fail(f'expected {needle!r} in {label}')


def require_absent(source: str, needle: str, label: str) -> None:
    if needle in source:
        fail(f'unexpected {needle!r} in {label}')


def replace_exact(source: str, old: str, new: str, expected_count: int, label: str) -> str:
    count = source.count(old)
    if count != expected_count:
        fail(f'expected {expected_count} occurrence(s) of {old!r} in {label}, got {count}')
    return source.replace(old, new)


def replace_at_least(source: str, old: str, new: str, min_count: int, label: str) -> str:
    count = source.count(old)
    if count < min_count:
        fail(f'expected at least {min_count} occurrence(s) of {old!r} in {label}, got {count}')
    return source.replace(old, new)


def read_png_dimensions(png_path: Path) -> tuple[int, int]:
    header = png_path.read_bytes()[:24]
    if len(header) < 24 or header[:8] != b'\x89PNG\r\n\x1a\n' or header[12:16] != b'IHDR':
        fail(f'invalid PNG header in {png_path.relative_to(ROOT)}')
    width, height = struct.unpack('>II', header[16:24])
    return width, height


def validate_icon_assets() -> dict[str, Path]:
    resolved_paths: dict[str, Path] = {}
    for asset_name, imageset_name in ICON_ASSETS:
        imageset_dir = ASSETS_ROOT / imageset_name
        if not imageset_dir.is_dir():
            fail(f'missing imageset directory: {imageset_dir.relative_to(ROOT)}')
        contents_path = imageset_dir / 'Contents.json'
        if not contents_path.is_file():
            fail(f'missing Contents.json: {contents_path.relative_to(ROOT)}')
        try:
            contents = json.loads(contents_path.read_text(encoding='utf-8'))
        except (OSError, json.JSONDecodeError) as exc:
            fail(f'invalid JSON in {contents_path.relative_to(ROOT)}: {exc}')
        images = contents.get('images')
        if not isinstance(images, list) or not images:
            fail(f'expected non-empty images list in {contents_path.relative_to(ROOT)}')
        filenames = [
            entry.get('filename')
            for entry in images
            if isinstance(entry, dict) and isinstance(entry.get('filename'), str) and entry.get('filename')
        ]
        if len(filenames) != 1:
            fail(f'expected exactly 1 image filename in {contents_path.relative_to(ROOT)}, got {filenames!r}')
        png_path = imageset_dir / filenames[0]
        if not png_path.is_file():
            fail(f'missing PNG referenced by {contents_path.relative_to(ROOT)}: {png_path.relative_to(ROOT)}')
        if png_path.suffix.lower() != '.png':
            fail(f'expected PNG asset in {imageset_name}, got {png_path.name}')
        width, height = read_png_dimensions(png_path)
        if width != 1024 or height != 1024:
            fail(f'expected 1024x1024 PNG in {png_path.relative_to(ROOT)}, got {width}x{height}')
        resolved_paths[asset_name] = png_path
    return resolved_paths


def validate_app_icon_sets() -> dict[str, Path]:
    resolved_masters: dict[str, Path] = {}
    for set_name, appiconset_name in APP_ICON_SETS:
        appiconset_dir = ASSETS_ROOT / appiconset_name
        if not appiconset_dir.is_dir():
            fail(f'missing appiconset directory: {appiconset_dir.relative_to(ROOT)}')
        contents_path = appiconset_dir / 'Contents.json'
        if not contents_path.is_file():
            fail(f'missing Contents.json: {contents_path.relative_to(ROOT)}')
        try:
            contents = json.loads(contents_path.read_text(encoding='utf-8'))
        except (OSError, json.JSONDecodeError) as exc:
            fail(f'invalid JSON in {contents_path.relative_to(ROOT)}: {exc}')
        images = contents.get('images')
        if not isinstance(images, list) or len(images) != 10:
            got = len(images) if isinstance(images, list) else type(images).__name__
            fail(f'expected 10 image entries in {contents_path.relative_to(ROOT)}, got {got}')
        seen_filenames: set[str] = set()
        master_path = None
        for entry in images:
            if not isinstance(entry, dict):
                fail(f'invalid image entry in {contents_path.relative_to(ROOT)}: {entry!r}')
            filename = entry.get('filename')
            size_str = entry.get('size')
            scale_str = entry.get('scale')
            if not (isinstance(filename, str) and filename and isinstance(size_str, str) and isinstance(scale_str, str)):
                fail(f'incomplete image entry in {contents_path.relative_to(ROOT)}: {entry!r}')
            if filename in seen_filenames:
                fail(f'duplicate filename {filename!r} in {contents_path.relative_to(ROOT)}')
            seen_filenames.add(filename)

            size_parts = size_str.split('x')
            if len(size_parts) != 2 or not all(part.isdigit() and int(part) > 0 for part in size_parts):
                fail(f'invalid size {size_str!r} in {contents_path.relative_to(ROOT)}')
            if not (scale_str.endswith('x') and scale_str[:-1].isdigit() and int(scale_str[:-1]) > 0):
                fail(f'invalid scale {scale_str!r} in {contents_path.relative_to(ROOT)}')
            scale = int(scale_str[:-1])
            expected_width = int(size_parts[0]) * scale
            expected_height = int(size_parts[1]) * scale

            png_path = appiconset_dir / filename
            if not png_path.is_file():
                fail(f'missing PNG referenced by {contents_path.relative_to(ROOT)}: {png_path.relative_to(ROOT)}')
            if png_path.suffix.lower() != '.png':
                fail(f'expected PNG asset in {appiconset_name}, got {png_path.name}')
            width, height = read_png_dimensions(png_path)
            if width != expected_width or height != expected_height:
                fail(
                    f'expected {expected_width}x{expected_height} PNG in {png_path.relative_to(ROOT)} '
                    f'({size_str} @ {scale_str}), got {width}x{height}'
                )
            if filename == 'icon_512x512@2x.png':
                if width != 1024 or height != 1024:
                    fail(f'expected 1024x1024 master PNG in {png_path.relative_to(ROOT)}, got {width}x{height}')
                master_path = png_path

        if master_path is None:
            fail(f'missing icon_512x512@2x.png entry in {contents_path.relative_to(ROOT)}')
        resolved_masters[set_name] = master_path
    return resolved_masters


def verify_app_delegate_sync_launch(delegate_src: str) -> None:
    launch_body = extract_braced_block(
        delegate_src,
        'func applicationDidFinishLaunching(_ notification: Notification) {',
        'AppDelegate.swift applicationDidFinishLaunching',
        include_header=False,
    )

    search_pos = 0
    while True:
        async_idx = launch_body.find('DispatchQueue.main.async', search_pos)
        if async_idx < 0:
            break
        brace_start = launch_body.find('{', async_idx)
        if brace_start >= 0:
            depth = 0
            block_end = -1
            for pos in range(brace_start, len(launch_body)):
                ch = launch_body[pos]
                if ch == '{':
                    depth += 1
                elif ch == '}':
                    depth -= 1
                    if depth == 0:
                        block_end = pos + 1
                        break
            if block_end < 0:
                fail('unbalanced braces in DispatchQueue.main.async block in AppDelegate.swift')
            async_block = launch_body[async_idx:block_end]
            if 'AppIconManager.shared.apply(' in async_block:
                fail('AppDelegate.swift must call AppIconManager.shared.apply( synchronously, not inside DispatchQueue.main.async')
            search_pos = block_end
        else:
            search_pos = async_idx + len('DispatchQueue.main.async')

    normal_launch_body = launch_body
    if 'if CaptureRun.isEnabled {' in normal_launch_body:
        capture_block = extract_braced_block(
            normal_launch_body,
            'if CaptureRun.isEnabled {',
            'AppDelegate.swift CaptureRun.isEnabled',
            include_header=True,
        )
        normal_launch_body = normal_launch_body.replace(capture_block, '', 1)

    show_main_idx = normal_launch_body.find('windows.showMain()')
    if show_main_idx < 0:
        fail("expected 'windows.showMain()' in AppDelegate.swift applicationDidFinishLaunching")
    apply_idx = normal_launch_body.find('AppIconManager.shared.apply(')
    if apply_idx < 0:
        fail("expected synchronous 'AppIconManager.shared.apply(' in AppDelegate.swift normal launch path")
    if apply_idx >= show_main_idx:
        fail("AppDelegate.swift must call 'AppIconManager.shared.apply(' synchronously before 'windows.showMain()'")


SWIFT_HARNESS_TEMPLATE = '''import AppKit
import Foundation
import Observation

enum AppEdition: String, Sendable { case release, dev, preview }

@MainActor
enum AppInfo {
    static var edition: AppEdition = .release
    static var version = "3.0.28"
    static var build = "335"
}

@MainActor
enum CaptureRun {
    static var isEnabled = false
}

private final class FakeDefaults: @unchecked Sendable {
    static let standard = FakeDefaults()

    private let lock = NSLock()
    private var strings: [String: String] = [:]

    func reset() {
        lock.lock()
        strings = [:]
        lock.unlock()
    }

    func string(forKey defaultName: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return strings[defaultName]
    }

    func set(_ value: String?, forKey defaultName: String) {
        lock.lock()
        strings[defaultName] = value
        lock.unlock()
    }
}

__APP_ICON_CHOICE_DECL__

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \\(message)\\n", stderr)
        exit(1)
    }
}

private func loadBitmap(atPath path: String) -> NSBitmapImageRep {
    let url = URL(fileURLWithPath: path)
    guard let data = try? Data(contentsOf: url),
          let rep = NSBitmapImageRep(data: data) else {
        fputs("FAIL: could not decode PNG bitmap at \\(path)\\n", stderr)
        exit(1)
    }
    return rep
}

private func loadNSImage(atPath path: String) -> NSImage {
    let url = URL(fileURLWithPath: path)
    guard let data = try? Data(contentsOf: url),
          let image = NSImage(data: data) else {
        fputs("FAIL: could not load NSImage at \\(path)\\n", stderr)
        exit(1)
    }
    return image
}

private func makeSolidImage(color: NSColor, pixels: Int = 1024) -> NSImage {
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixels,
        pixelsHigh: pixels,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: pixels * 4,
        bitsPerPixel: 32
    ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
        fputs("FAIL: could not allocate solid sentinel bitmap\\n", stderr)
        exit(1)
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    color.setFill()
    NSRect(x: 0, y: 0, width: pixels, height: pixels).fill()
    NSGraphicsContext.restoreGraphicsState()
    let image = NSImage(size: NSSize(width: pixels, height: pixels))
    image.addRepresentation(bitmap)
    return image
}

private func rgbaBytes(of image: NSImage, pixels: Int = 1024) -> [UInt8] {
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixels,
        pixelsHigh: pixels,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: pixels * 4,
        bitsPerPixel: 32
    ), let context = NSGraphicsContext(bitmapImageRep: bitmap),
       let raw = bitmap.bitmapData else {
        fputs("FAIL: could not allocate bitmap for pixel comparison\\n", stderr)
        exit(1)
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    NSColor.clear.setFill()
    NSRect(x: 0, y: 0, width: pixels, height: pixels).fill()
    image.draw(
        in: NSRect(x: 0, y: 0, width: pixels, height: pixels),
        from: .zero,
        operation: .copy,
        fraction: 1
    )
    NSGraphicsContext.restoreGraphicsState()
    return Array(UnsafeBufferPointer(start: raw, count: pixels * pixels * 4))
}

private final class FakeAssetsStore: @unchecked Sendable {
    private let lock = NSLock()
    private var pngDataByName: [String: Data] = [:]

    func register(name: String, path: String) {
        let url = URL(fileURLWithPath: path)
        guard let data = try? Data(contentsOf: url) else {
            fputs("FAIL: could not read asset PNG data for \\(name) at \\(path)\\n", stderr)
            exit(1)
        }
        lock.lock()
        pngDataByName[name] = data
        lock.unlock()
    }

    func image(named name: String) -> NSImage? {
        lock.lock()
        let data = pngDataByName[name]
        lock.unlock()
        guard let data else { return nil }
        return NSImage(data: data)
    }
}

private enum FakeAssets {
    static let store = FakeAssetsStore()
    static func image(named name: String) -> NSImage? {
        store.image(named: name)
    }
}

private enum FakeBundle {
    static let path = "/FakeApplications/Tivano.app"
    static func installedBundlePath() -> String? {
        path
    }
}

private final class FakeAppState: @unchecked Sendable {
    private let lock = NSLock()
    private var nativeBundleIcon: NSImage!
    private var diskCustomIcon: NSImage?
    private var runtimeOverrideIcon: NSImage?
    private var setNilCount: Int = 0
    private var dockDisplayCount: Int = 0

    func reset(nativeBundleIcon: NSImage, staleDiskCustomIcon: NSImage?) {
        lock.lock()
        self.nativeBundleIcon = nativeBundleIcon
        self.diskCustomIcon = staleDiskCustomIcon
        self.runtimeOverrideIcon = nil
        self.setNilCount = 0
        self.dockDisplayCount = 0
        lock.unlock()
    }

    /// Simulates AppKit's NSApp.applicationIconImage:
    /// Setting a non-nil image overrides the Dock icon immediately.
    /// Setting nil clears the runtime override and reads back the bundle's on-disk icon,
    /// returning stale diskCustomIcon whenever Icon\\r has not yet been cleared.
    func getApplicationIconImage() -> NSImage! {
        lock.lock()
        defer { lock.unlock() }
        if let runtimeOverrideIcon {
            return runtimeOverrideIcon
        }
        return diskCustomIcon ?? nativeBundleIcon
    }

    func setApplicationIconImage(_ image: NSImage?) {
        lock.lock()
        if image == nil {
            setNilCount += 1
        }
        runtimeOverrideIcon = image
        lock.unlock()
    }

    func recordDockDisplay() {
        lock.lock()
        dockDisplayCount += 1
        lock.unlock()
    }

    func readDockDisplayCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return dockDisplayCount
    }

    func readSetNilCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return setNilCount
    }

    func updateDiskCustomIcon(_ icon: NSImage?, clobberRuntimeWith sentinel: NSImage?) {
        lock.lock()
        diskCustomIcon = icon
        if icon == nil, let sentinel {
            runtimeOverrideIcon = sentinel
        }
        lock.unlock()
    }
}

private let fakeAppState = FakeAppState()

@MainActor
private final class FakeDockTile {
    func display() {
        fakeAppState.recordDockDisplay()
    }
}

@MainActor
private final class StubApp {
    static let shared = StubApp()
    let dockTile = FakeDockTile()

    var applicationIconImage: NSImage! {
        get { fakeAppState.getApplicationIconImage() }
        set { fakeAppState.setApplicationIconImage(newValue) }
    }
}

private struct SetIconCall: Sendable {
    let path: String
    let imageData: Data?
}

private final class FakeWorkspace: @unchecked Sendable {
    static let shared = FakeWorkspace()

    private let lock = NSLock()
    private var calls: [SetIconCall] = []
    private var nextGate: DispatchSemaphore?
    private var nextEnteredGate: DispatchSemaphore?
    private var clobberSentinel: NSImage?
    private var diskCustomIcon = false

    func reset(clobberSentinel: NSImage, hasDiskCustomIcon: Bool) {
        lock.lock()
        calls = []
        nextGate = nil
        nextEnteredGate = nil
        self.clobberSentinel = clobberSentinel
        self.diskCustomIcon = hasDiskCustomIcon
        lock.unlock()
    }

    func hasCustomBundleIcon(at bundlePath: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return bundlePath == FakeBundle.path && diskCustomIcon
    }

    func armGate() -> DispatchSemaphore {
        let sem = DispatchSemaphore(value: 0)
        lock.lock()
        nextGate = sem
        nextEnteredGate = nil
        lock.unlock()
        return sem
    }

    func armBlockingGate() -> (entered: DispatchSemaphore, release: DispatchSemaphore) {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        lock.lock()
        nextEnteredGate = entered
        nextGate = release
        lock.unlock()
        return (entered, release)
    }

    func recordedCalls() -> [SetIconCall] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    @discardableResult
    func setIcon(_ image: NSImage?, forFile fullPath: String, options: NSWorkspace.IconCreationOptions = []) -> Bool {
        lock.lock()
        let entered = nextEnteredGate
        nextEnteredGate = nil
        let gate = nextGate
        nextGate = nil
        let sentinel = clobberSentinel
        lock.unlock()

        entered?.signal()
        if let gate {
            _ = gate.wait(timeout: .now() + .seconds(10))
        }

        let data = image?.tiffRepresentation
        lock.lock()
        calls.append(SetIconCall(path: fullPath, imageData: data))
        diskCustomIcon = (image != nil)
        lock.unlock()

        fakeAppState.updateDiskCustomIcon(image, clobberRuntimeWith: image == nil ? sentinel : nil)
        return true
    }
}

__APP_ICON_MANAGER_DECL__

private struct EditionRenderedSet {
    let liquidGlass: [UInt8]
    let texture: [UInt8]
    let create: [UInt8]
}

@main
struct AppIconChoiceChecks {
    @MainActor
    static func main() async {
        expect(CommandLine.arguments.count == 7, "expected 3 AppIconChoice PNG paths and 3 AppIcon master PNG paths as arguments")
        let liquidGlassPath = CommandLine.arguments[1]
        let texturePath = CommandLine.arguments[2]
        let creationPath = CommandLine.arguments[3]
        let appIconPath = CommandLine.arguments[4]
        let appIconDevPath = CommandLine.arguments[5]
        let appIconPreviewPath = CommandLine.arguments[6]

        let assetEntries: [(String, String)] = [
            ("AppIconChoiceLiquidGlass", liquidGlassPath),
            ("AppIconChoiceTexture", texturePath),
            ("AppIconChoiceCreation", creationPath),
        ]

        // 1a. Verify all 3 AppIconChoice PNG assets: 1024x1024, all 4 corners transparent, center (512,512) opaque.
        for (name, path) in assetEntries {
            let rep = loadBitmap(atPath: path)
            expect(rep.pixelsWide == 1024 && rep.pixelsHigh == 1024, "\\(name): expected 1024x1024 bitmap, got \\(rep.pixelsWide)x\\(rep.pixelsHigh)")
            for (x, y) in [(0, 0), (1023, 0), (0, 1023), (1023, 1023)] {
                guard let corner = rep.colorAt(x: x, y: y) else {
                    expect(false, "\\(name): could not sample corner (\\(x), \\(y))")
                    return
                }
                expect(corner.alphaComponent <= 0.01, "\\(name): corner (\\(x), \\(y)) must be transparent, got alpha=\\(corner.alphaComponent)")
            }
            guard let center = rep.colorAt(x: 512, y: 512) else {
                expect(false, "\\(name): could not sample center (512, 512)")
                return
            }
            expect(center.alphaComponent >= 0.99, "\\(name): center (512, 512) must be opaque, got alpha=\\(center.alphaComponent)")
            FakeAssets.store.register(name: name, path: path)
        }

        // 1b. Verify all 3 static AppIcon 1024x1024 masters: opaque corners (alpha == 255) and predominantly blue (avgB > avgG > avgR).
        let appIconMasters: [(String, String)] = [
            ("AppIcon", appIconPath),
            ("AppIconDev", appIconDevPath),
            ("AppIconPreview", appIconPreviewPath),
        ]
        for (name, path) in appIconMasters {
            let rep = loadBitmap(atPath: path)
            expect(rep.pixelsWide == 1024 && rep.pixelsHigh == 1024, "\\(name): expected 1024x1024 master bitmap, got \\(rep.pixelsWide)x\\(rep.pixelsHigh)")
            let masterImage = loadNSImage(atPath: path)
            let bytes = rgbaBytes(of: masterImage, pixels: 1024)
            for (x, y) in [(0, 0), (1023, 0), (0, 1023), (1023, 1023)] {
                let alpha = bytes[(y * 1024 + x) * 4 + 3]
                expect(alpha == 255, "\\(name): corner (\\(x), \\(y)) must be opaque (alpha == 255), got \\(alpha)")
            }
            var sumR: UInt64 = 0
            var sumG: UInt64 = 0
            var sumB: UInt64 = 0
            var offset = 0
            while offset < bytes.count {
                sumR += UInt64(bytes[offset])
                sumG += UInt64(bytes[offset + 1])
                sumB += UInt64(bytes[offset + 2])
                offset += 4
            }
            let pixelCount = Double(1024 * 1024)
            let avgR = Double(sumR) / pixelCount
            let avgG = Double(sumG) / pixelCount
            let avgB = Double(sumB) / pixelCount
            expect(
                avgB > avgG && avgG > avgR,
                "\\(name): expected predominantly blue master icon (avgB > avgG > avgR), got R=\\(avgR) G=\\(avgG) B=\\(avgB)"
            )
        }

        // 2. Verify AppIconChoice resolution and asset naming.
        expect(AppIconChoice.automatic.resolved(for: .liquidGlass) == .liquidGlass, "automatic + liquidGlass")
        expect(AppIconChoice.automatic.resolved(for: .texture) == .texture, "automatic + texture")
        expect(AppIconChoice.automatic.resolved(for: .create) == .create, "automatic + create")
        expect(AppIconChoice.liquidGlass.resolved(for: .texture) == .liquidGlass, "explicit liquidGlass")
        expect(AppIconChoice.texture.resolved(for: .liquidGlass) == .texture, "explicit texture")
        expect(AppIconChoice.create.resolved(for: .liquidGlass) == .create, "explicit create")
        expect(AppIconChoice.assetName(for: .liquidGlass) == "AppIconChoiceLiquidGlass", "liquidGlass assetName")
        expect(AppIconChoice.assetName(for: .texture) == "AppIconChoiceTexture", "texture assetName")
        expect(AppIconChoice.assetName(for: .create) == "AppIconChoiceCreation", "create assetName")

        let baseLiquidGlassImage = loadNSImage(atPath: liquidGlassPath)
        let baseTextureImage = loadNSImage(atPath: texturePath)
        let baseCreationImage = loadNSImage(atPath: creationPath)

        let baseLiquidGlassBytes = rgbaBytes(of: baseLiquidGlassImage)
        let baseTextureBytes = rgbaBytes(of: baseTextureImage)
        let baseCreationBytes = rgbaBytes(of: baseCreationImage)
        expect(baseLiquidGlassBytes != baseTextureBytes, "LiquidGlass and Texture assets must differ")
        expect(baseTextureBytes != baseCreationBytes, "Texture and Creation assets must differ")
        expect(baseLiquidGlassBytes != baseCreationBytes, "LiquidGlass and Creation assets must differ")

        let nativeSentinel = makeSolidImage(color: NSColor(srgbRed: 0.1, green: 0.7, blue: 0.6, alpha: 1))
        let nativeSentinelBytes = rgbaBytes(of: nativeSentinel)
        let clobberSentinel = makeSolidImage(color: NSColor(srgbRed: 0.9, green: 0.1, blue: 0.2, alpha: 1))
        let clobberSentinelBytes = rgbaBytes(of: clobberSentinel)

        // Sanity-check the StubApp stale Icon\\r simulation:
        // setting applicationIconImage = nil while a stale .texture custom icon exists on disk reads back .texture.
        fakeAppState.reset(nativeBundleIcon: nativeSentinel, staleDiskCustomIcon: baseTextureImage)
        StubApp.shared.applicationIconImage = nil
        guard let fallbackRead = StubApp.shared.applicationIconImage else {
            expect(false, "StubApp fallback read must be non-nil")
            return
        }
        expect(rgbaBytes(of: fallbackRead) == baseTextureBytes, "StubApp nil fallback must reproduce stale .texture read-back")

        // 3. Verify all 3 editions across .liquidGlass -> .texture -> .create -> .automatic(style: .liquidGlass)
        //    plus cold-start fast path and on-disk Icon\\r self-heal behavior.
        var renderedByEdition: [AppEdition: EditionRenderedSet] = [:]

        for edition in [AppEdition.release, .dev, .preview] {
            AppInfo.edition = edition
            let expectedLiquidGlassSignature = "\\(FakeBundle.path)|\\(edition.rawValue)|\\(ThemeStyle.liquidGlass.rawValue)|\\(AppInfo.version)|\\(AppInfo.build)|v2"
            let expectedTextureSignature = "\\(FakeBundle.path)|\\(edition.rawValue)|\\(ThemeStyle.texture.rawValue)|\\(AppInfo.version)|\\(AppInfo.build)|v2"

            FakeDefaults.standard.reset()
            fakeAppState.reset(nativeBundleIcon: nativeSentinel, staleDiskCustomIcon: baseTextureImage)
            FakeWorkspace.shared.reset(clobberSentinel: clobberSentinel, hasDiskCustomIcon: true)

            let manager = AppIconManager()

            // Step A: switch to .liquidGlass while stale .texture Icon\\r is still on disk.
            let gateGlass = FakeWorkspace.shared.armGate()
            manager.apply(choice: .liquidGlass, style: .liquidGlass)
            guard let glassDockImmediate = StubApp.shared.applicationIconImage else {
                expect(false, "\\(edition): Dock icon missing immediately after .liquidGlass")
                return
            }
            let glassBytes = rgbaBytes(of: glassDockImmediate)
            expect(rgbaBytes(of: manager.image) == glassBytes, "\\(edition): manager.image must immediately match Dock icon for .liquidGlass")
            expect(glassBytes != baseTextureBytes, "\\(edition): .liquidGlass must immediately leave stale .texture custom icon")
            expect(glassBytes != nativeSentinelBytes, "\\(edition): .liquidGlass must render from AppIconChoiceLiquidGlass rather than fallback sentinel")
            expect(fakeAppState.readSetNilCount() == 0, "\\(edition): .liquidGlass must never set applicationIconImage = nil")
            expect(fakeAppState.readDockDisplayCount() == 1, "\\(edition): .liquidGlass must immediately call dockTile.display()")
            if edition == .release {
                expect(glassBytes == baseLiquidGlassBytes, "release .liquidGlass must match base asset")
            } else {
                expect(glassBytes != baseLiquidGlassBytes, "\\(edition) .liquidGlass must include edition badge")
            }
            gateGlass.signal()
            await manager.pendingBundleWrite?.value

            let callsAfterGlass = FakeWorkspace.shared.recordedCalls()
            expect(callsAfterGlass.count == 1, "\\(edition): expected 1 setIcon call after .liquidGlass, got \\(callsAfterGlass.count)")
            expect(callsAfterGlass[0].path == FakeBundle.path, "\\(edition): setIcon path mismatch after .liquidGlass")
            expect(callsAfterGlass[0].imageData == nil, "\\(edition): .liquidGlass must pass nil to setIcon to clear stale Icon\\\\r")
            expect(!FakeWorkspace.shared.hasCustomBundleIcon(at: FakeBundle.path), "\\(edition): .liquidGlass setIcon(nil) must clear diskCustomIcon")
            guard let glassDockPostClear = StubApp.shared.applicationIconImage else {
                expect(false, "\\(edition): Dock icon missing after setIcon(nil) for .liquidGlass")
                return
            }
            let glassPostClearBytes = rgbaBytes(of: glassDockPostClear)
            expect(glassPostClearBytes != clobberSentinelBytes, "\\(edition): post-setIcon(nil) MainActor re-apply must recover from IconServices clobber")
            expect(glassPostClearBytes == glassBytes, "\\(edition): post-setIcon(nil) Dock icon must match rendered .liquidGlass icon")
            expect(fakeAppState.readDockDisplayCount() == 2, "\\(edition): post-setIcon(nil) recovery must call dockTile.display()")

            // Step B: switch to .texture
            let gateTexture = FakeWorkspace.shared.armGate()
            manager.apply(choice: .texture, style: .liquidGlass)
            guard let textureDock = StubApp.shared.applicationIconImage else {
                expect(false, "\\(edition): Dock icon missing after .texture")
                return
            }
            let textureBytes = rgbaBytes(of: textureDock)
            expect(rgbaBytes(of: manager.image) == textureBytes, "\\(edition): manager.image must match Dock icon for .texture")
            expect(textureBytes != glassBytes, "\\(edition): .texture must differ from .liquidGlass")
            expect(textureBytes != baseLiquidGlassBytes, "\\(edition): .texture must not equal base .liquidGlass asset")
            expect(textureBytes != nativeSentinelBytes, "\\(edition): .texture must render from AppIconChoiceTexture rather than fallback sentinel")
            expect(fakeAppState.readSetNilCount() == 0, "\\(edition): .texture must never set applicationIconImage = nil")
            expect(fakeAppState.readDockDisplayCount() == 3, "\\(edition): .texture must call dockTile.display()")
            if edition == .release {
                expect(textureBytes == baseTextureBytes, "release .texture must match base Texture asset")
            } else {
                expect(textureBytes != baseTextureBytes, "\\(edition) .texture must include edition badge")
            }
            gateTexture.signal()
            await manager.pendingBundleWrite?.value

            let callsAfterTexture = FakeWorkspace.shared.recordedCalls()
            expect(callsAfterTexture.count == 2, "\\(edition): expected 2 setIcon calls after .texture, got \\(callsAfterTexture.count)")
            expect(callsAfterTexture[1].path == FakeBundle.path, "\\(edition): setIcon path mismatch after .texture")
            guard let textureWriteData = callsAfterTexture[1].imageData, !textureWriteData.isEmpty, NSImage(data: textureWriteData) != nil else {
                expect(false, "\\(edition): .texture must pass non-empty image data to setIcon")
                return
            }
            expect(FakeWorkspace.shared.hasCustomBundleIcon(at: FakeBundle.path), "\\(edition): .texture setIcon must mark diskCustomIcon present")

            // Step C: switch to .create
            let gateCreate = FakeWorkspace.shared.armGate()
            manager.apply(choice: .create, style: .liquidGlass)
            guard let createDock = StubApp.shared.applicationIconImage else {
                expect(false, "\\(edition): Dock icon missing after .create")
                return
            }
            let createBytes = rgbaBytes(of: createDock)
            expect(rgbaBytes(of: manager.image) == createBytes, "\\(edition): manager.image must match Dock icon for .create")
            expect(createBytes != glassBytes && createBytes != textureBytes, "\\(edition): .create must differ from .liquidGlass and .texture")
            expect(fakeAppState.readSetNilCount() == 0, "\\(edition): .create must never set applicationIconImage = nil")
            expect(fakeAppState.readDockDisplayCount() == 4, "\\(edition): .create must call dockTile.display()")
            if edition == .release {
                expect(createBytes == baseCreationBytes, "release .create must match base Creation asset")
            } else {
                expect(createBytes != baseCreationBytes, "\\(edition) .create must include edition badge")
            }
            gateCreate.signal()
            await manager.pendingBundleWrite?.value

            let callsAfterCreate = FakeWorkspace.shared.recordedCalls()
            expect(callsAfterCreate.count == 3, "\\(edition): expected 3 setIcon calls after .create, got \\(callsAfterCreate.count)")
            expect(callsAfterCreate[2].path == FakeBundle.path, "\\(edition): setIcon path mismatch after .create")
            guard let createWriteData = callsAfterCreate[2].imageData, !createWriteData.isEmpty, NSImage(data: createWriteData) != nil else {
                expect(false, "\\(edition): .create must pass non-empty image data to setIcon")
                return
            }
            expect(createWriteData != textureWriteData, "\\(edition): .create and .texture setIcon payloads must differ")
            expect(FakeWorkspace.shared.hasCustomBundleIcon(at: FakeBundle.path), "\\(edition): .create setIcon must keep diskCustomIcon present")

            // Step D: switch to .automatic(style: .liquidGlass) with disk custom icon present (exercises renderedCache hit path for .liquidGlass!).
            let gateAutoGlass = FakeWorkspace.shared.armGate()
            manager.apply(choice: .automatic, style: .liquidGlass)
            guard let autoGlassDockImmediate = StubApp.shared.applicationIconImage else {
                expect(false, "\\(edition): Dock icon missing immediately after .automatic(style: .liquidGlass)")
                return
            }
            let autoGlassBytes = rgbaBytes(of: autoGlassDockImmediate)
            expect(autoGlassBytes == glassBytes, "\\(edition): .automatic(style: .liquidGlass) must reuse rendered .liquidGlass icon")
            expect(rgbaBytes(of: manager.image) == glassBytes, "\\(edition): manager.image must match .liquidGlass after .automatic(style: .liquidGlass)")
            expect(autoGlassBytes != createBytes && autoGlassBytes != textureBytes, "\\(edition): .automatic(style: .liquidGlass) must not retain .create or .texture")
            expect(fakeAppState.readSetNilCount() == 0, "\\(edition): cached .liquidGlass must never set applicationIconImage = nil")
            expect(fakeAppState.readDockDisplayCount() == 5, "\\(edition): cached .liquidGlass must immediately call dockTile.display()")
            gateAutoGlass.signal()
            await manager.pendingBundleWrite?.value

            let callsAfterAutoGlass = FakeWorkspace.shared.recordedCalls()
            expect(callsAfterAutoGlass.count == 4, "\\(edition): expected 4 setIcon calls after .automatic(style: .liquidGlass), got \\(callsAfterAutoGlass.count)")
            expect(callsAfterAutoGlass[3].path == FakeBundle.path, "\\(edition): setIcon path mismatch after .automatic(style: .liquidGlass)")
            expect(callsAfterAutoGlass[3].imageData == nil, "\\(edition): cached .liquidGlass must still pass nil to setIcon")
            expect(!FakeWorkspace.shared.hasCustomBundleIcon(at: FakeBundle.path), "\\(edition): cached .liquidGlass setIcon(nil) must clear diskCustomIcon")
            guard let autoGlassPostClear = StubApp.shared.applicationIconImage else {
                expect(false, "\\(edition): Dock icon missing after cached .liquidGlass setIcon(nil)")
                return
            }
            let autoGlassPostClearBytes = rgbaBytes(of: autoGlassPostClear)
            expect(autoGlassPostClearBytes != clobberSentinelBytes, "\\(edition): cached .liquidGlass post-setIcon(nil) recovery must beat clobber sentinel")
            expect(autoGlassPostClearBytes == glassBytes, "\\(edition): cached .liquidGlass post-setIcon(nil) recovery must restore .liquidGlass icon")
            expect(fakeAppState.readDockDisplayCount() == 6, "\\(edition): cached .liquidGlass post-setIcon(nil) recovery must call dockTile.display()")
            expect(
                FakeDefaults.standard.string(forKey: "appIcon_writtenBundleSignature") == expectedLiquidGlassSignature,
                "\\(edition): FakeDefaults must record the '|v2' .liquidGlass bundle signature"
            )

            // Step E1: clean .liquidGlass cold start (hasDiskCustomIcon: false, empty defaults)
            // takes the fast path without calling setIcon or dockTile.display() and records the '|v2' signature.
            FakeDefaults.standard.reset()
            fakeAppState.reset(nativeBundleIcon: nativeSentinel, staleDiskCustomIcon: nil)
            FakeWorkspace.shared.reset(clobberSentinel: clobberSentinel, hasDiskCustomIcon: false)
            let cleanGlassManager = AppIconManager()
            cleanGlassManager.apply(choice: .liquidGlass, style: .liquidGlass)
            await cleanGlassManager.pendingBundleWrite?.value
            expect(
                cleanGlassManager.pendingBundleWrite == nil,
                "\\(edition): E1 clean .liquidGlass cold start must skip scheduling setIcon"
            )
            expect(
                FakeWorkspace.shared.recordedCalls().isEmpty,
                "\\(edition): E1 clean .liquidGlass cold start must not call setIcon"
            )
            expect(
                fakeAppState.readDockDisplayCount() == 0,
                "\\(edition): E1 clean .liquidGlass cold start must not call dockTile.display()"
            )
            expect(
                fakeAppState.readSetNilCount() == 0,
                "\\(edition): E1 clean .liquidGlass cold start must never set applicationIconImage = nil"
            )
            expect(
                FakeDefaults.standard.string(forKey: "appIcon_writtenBundleSignature") == expectedLiquidGlassSignature,
                "\\(edition): E1 clean .liquidGlass cold start must record the '|v2' signature in FakeDefaults"
            )

            // Step E2: matching '|v2' .texture signature with missing Icon\\r (hasDiskCustomIcon: false)
            // self-heals by calling setIcon(non-empty texture data) and sets Dock to .texture.
            FakeDefaults.standard.reset()
            FakeDefaults.standard.set(expectedTextureSignature, forKey: "appIcon_writtenBundleSignature")
            fakeAppState.reset(nativeBundleIcon: nativeSentinel, staleDiskCustomIcon: nil)
            FakeWorkspace.shared.reset(clobberSentinel: clobberSentinel, hasDiskCustomIcon: false)
            let healTextureManager = AppIconManager()
            let gateHealTexture = FakeWorkspace.shared.armGate()
            healTextureManager.apply(choice: .texture, style: .liquidGlass)
            guard let healTextureDock = StubApp.shared.applicationIconImage else {
                expect(false, "\\(edition): E2 Dock icon missing after apply(.texture)")
                return
            }
            expect(
                rgbaBytes(of: healTextureDock) == textureBytes,
                "\\(edition): E2 self-heal must set Dock to rendered .texture icon"
            )
            expect(
                rgbaBytes(of: healTextureManager.image) == textureBytes,
                "\\(edition): E2 manager.image must match rendered .texture icon"
            )
            expect(
                fakeAppState.readSetNilCount() == 0,
                "\\(edition): E2 self-heal .texture must never set applicationIconImage = nil"
            )
            expect(
                fakeAppState.readDockDisplayCount() == 1,
                "\\(edition): E2 self-heal .texture must call dockTile.display()"
            )
            expect(
                healTextureManager.pendingBundleWrite != nil,
                "\\(edition): E2 missing Icon\\\\r must schedule self-heal setIcon even when signature matches"
            )
            gateHealTexture.signal()
            await healTextureManager.pendingBundleWrite?.value
            let e2Calls = FakeWorkspace.shared.recordedCalls()
            expect(e2Calls.count == 1, "\\(edition): E2 expected 1 self-heal setIcon call, got \\(e2Calls.count)")
            expect(e2Calls[0].path == FakeBundle.path, "\\(edition): E2 setIcon path mismatch")
            guard let e2TextureData = e2Calls[0].imageData, !e2TextureData.isEmpty, let e2Image = NSImage(data: e2TextureData) else {
                expect(false, "\\(edition): E2 self-heal must pass non-empty texture image data to setIcon")
                return
            }
            expect(
                rgbaBytes(of: e2Image) == textureBytes,
                "\\(edition): E2 self-heal setIcon payload must match rendered .texture icon"
            )
            expect(
                FakeWorkspace.shared.hasCustomBundleIcon(at: FakeBundle.path),
                "\\(edition): E2 self-heal must restore diskCustomIcon"
            )

            // Step E3: matching '|v2' .texture signature with Icon\\r present (hasDiskCustomIcon: true)
            // skips duplicate setIcon while still setting Dock to .texture and calling dockTile.display().
            FakeDefaults.standard.reset()
            FakeDefaults.standard.set(expectedTextureSignature, forKey: "appIcon_writtenBundleSignature")
            fakeAppState.reset(nativeBundleIcon: nativeSentinel, staleDiskCustomIcon: baseTextureImage)
            FakeWorkspace.shared.reset(clobberSentinel: clobberSentinel, hasDiskCustomIcon: true)
            let skipTextureManager = AppIconManager()
            skipTextureManager.apply(choice: .texture, style: .liquidGlass)
            await skipTextureManager.pendingBundleWrite?.value
            expect(
                skipTextureManager.pendingBundleWrite == nil,
                "\\(edition): E3 matching '|v2' .texture signature with Icon\\\\r present must skip scheduling duplicate setIcon"
            )
            expect(
                FakeWorkspace.shared.recordedCalls().isEmpty,
                "\\(edition): E3 matching '|v2' .texture signature with Icon\\\\r present must skip duplicate setIcon call"
            )
            guard let skipTextureDock = StubApp.shared.applicationIconImage else {
                expect(false, "\\(edition): E3 Dock icon missing after apply(.texture)")
                return
            }
            expect(
                rgbaBytes(of: skipTextureDock) == textureBytes,
                "\\(edition): E3 must still apply rendered .texture Dock icon when signature and Icon\\\\r match"
            )
            expect(
                rgbaBytes(of: skipTextureManager.image) == textureBytes,
                "\\(edition): E3 manager.image must match rendered .texture icon"
            )
            expect(
                fakeAppState.readSetNilCount() == 0,
                "\\(edition): E3 signature-skipped .texture must never set applicationIconImage = nil"
            )
            expect(
                fakeAppState.readDockDisplayCount() == 1,
                "\\(edition): E3 signature-skipped .texture must still call dockTile.display()"
            )

            // Step E4: matching '|v2' .liquidGlass signature with stale Icon\\r present (hasDiskCustomIcon: true)
            // self-heals by setting Dock to .liquidGlass, calling setIcon(nil), and recovering from clobber.
            FakeDefaults.standard.reset()
            FakeDefaults.standard.set(expectedLiquidGlassSignature, forKey: "appIcon_writtenBundleSignature")
            fakeAppState.reset(nativeBundleIcon: nativeSentinel, staleDiskCustomIcon: baseTextureImage)
            FakeWorkspace.shared.reset(clobberSentinel: clobberSentinel, hasDiskCustomIcon: true)
            let healGlassManager = AppIconManager()
            let gateHealGlass = FakeWorkspace.shared.armGate()
            healGlassManager.apply(choice: .liquidGlass, style: .liquidGlass)
            guard let healGlassDockImmediate = StubApp.shared.applicationIconImage else {
                expect(false, "\\(edition): E4 Dock icon missing immediately after apply(.liquidGlass)")
                return
            }
            expect(
                rgbaBytes(of: healGlassDockImmediate) == glassBytes,
                "\\(edition): E4 self-heal must immediately set Dock to rendered .liquidGlass icon"
            )
            expect(
                rgbaBytes(of: healGlassManager.image) == glassBytes,
                "\\(edition): E4 manager.image must match rendered .liquidGlass icon"
            )
            expect(
                fakeAppState.readSetNilCount() == 0,
                "\\(edition): E4 self-heal .liquidGlass must never set applicationIconImage = nil"
            )
            expect(
                fakeAppState.readDockDisplayCount() == 1,
                "\\(edition): E4 self-heal .liquidGlass must immediately call dockTile.display()"
            )
            expect(
                healGlassManager.pendingBundleWrite != nil,
                "\\(edition): E4 stale Icon\\\\r must schedule setIcon(nil) even when '|v2' signature matches"
            )
            gateHealGlass.signal()
            await healGlassManager.pendingBundleWrite?.value
            let e4Calls = FakeWorkspace.shared.recordedCalls()
            expect(e4Calls.count == 1, "\\(edition): E4 expected 1 self-heal setIcon(nil) call, got \\(e4Calls.count)")
            expect(e4Calls[0].path == FakeBundle.path, "\\(edition): E4 setIcon path mismatch")
            expect(e4Calls[0].imageData == nil, "\\(edition): E4 self-heal must pass nil to setIcon to clear stale Icon\\\\r")
            expect(
                !FakeWorkspace.shared.hasCustomBundleIcon(at: FakeBundle.path),
                "\\(edition): E4 self-heal setIcon(nil) must clear diskCustomIcon"
            )
            guard let healGlassDockPostClear = StubApp.shared.applicationIconImage else {
                expect(false, "\\(edition): E4 Dock icon missing after setIcon(nil)")
                return
            }
            let healGlassPostClearBytes = rgbaBytes(of: healGlassDockPostClear)
            expect(
                healGlassPostClearBytes != clobberSentinelBytes,
                "\\(edition): E4 post-setIcon(nil) recovery must beat clobber sentinel"
            )
            expect(
                healGlassPostClearBytes == glassBytes,
                "\\(edition): E4 post-setIcon(nil) recovery must restore rendered .liquidGlass icon"
            )
            expect(
                fakeAppState.readDockDisplayCount() == 2,
                "\\(edition): E4 post-setIcon(nil) recovery must call dockTile.display()"
            )

            // Step F1: rapid switch clean .liquidGlass -> .texture -> .liquidGlass while .texture setIcon
            // is still in flight must NOT take the !expectsCustomIcon early return; it must chain setIcon(nil)
            // after the in-flight write so the bundle stays clean.
            FakeDefaults.standard.reset()
            fakeAppState.reset(nativeBundleIcon: nativeSentinel, staleDiskCustomIcon: nil)
            FakeWorkspace.shared.reset(clobberSentinel: clobberSentinel, hasDiskCustomIcon: false)
            let rapidForwardManager = AppIconManager()
            let (enteredF1, releaseF1) = FakeWorkspace.shared.armBlockingGate()
            rapidForwardManager.apply(choice: .texture, style: .liquidGlass)
            expect(
                enteredF1.wait(timeout: .now() + .seconds(5)) == .success,
                "\\(edition): F1 in-flight .texture setIcon must start before switching back to .liquidGlass"
            )
            expect(
                !FakeWorkspace.shared.hasCustomBundleIcon(at: FakeBundle.path),
                "\\(edition): F1 disk must still report no Icon\\\\r while .texture setIcon is blocked"
            )
            rapidForwardManager.apply(choice: .liquidGlass, style: .liquidGlass)
            expect(
                rapidForwardManager.pendingBundleWrite != nil,
                "\\(edition): F1 switching back to .liquidGlass while a write is in flight must queue a cleanup write"
            )
            releaseF1.signal()
            await rapidForwardManager.pendingBundleWrite?.value
            let f1Calls = FakeWorkspace.shared.recordedCalls()
            expect(f1Calls.count == 2, "\\(edition): F1 expected 2 chained setIcon calls (texture then nil), got \\(f1Calls.count)")
            expect(f1Calls[0].imageData != nil, "\\(edition): F1 first call must be the in-flight .texture write")
            expect(f1Calls[1].imageData == nil, "\\(edition): F1 second call must clear stale .texture Icon\\\\r with setIcon(nil)")
            expect(
                !FakeWorkspace.shared.hasCustomBundleIcon(at: FakeBundle.path),
                "\\(edition): F1 final disk state must have no custom Icon\\\\r"
            )
            expect(
                FakeDefaults.standard.string(forKey: "appIcon_writtenBundleSignature") == expectedLiquidGlassSignature,
                "\\(edition): F1 final signature must be .liquidGlass '|v2'"
            )
            guard let f1Dock = StubApp.shared.applicationIconImage else {
                expect(false, "\\(edition): F1 Dock icon missing after rapid switch back to .liquidGlass")
                return
            }
            expect(
                rgbaBytes(of: f1Dock) == glassBytes,
                "\\(edition): F1 final Dock icon must match rendered .liquidGlass"
            )
            expect(
                rapidForwardManager.pendingBundleWrite == nil,
                "\\(edition): F1 pendingBundleWrite must clear once the latest write completes"
            )

            // Step F2: rapid switch .texture (with matching signature + Icon\\r) -> .liquidGlass -> .texture
            // while setIcon(nil) is still in flight must NOT take the signature-match early return;
            // it must chain the .texture write after setIcon(nil) so the bundle keeps .texture.
            FakeDefaults.standard.reset()
            FakeDefaults.standard.set(expectedTextureSignature, forKey: "appIcon_writtenBundleSignature")
            fakeAppState.reset(nativeBundleIcon: nativeSentinel, staleDiskCustomIcon: baseTextureImage)
            FakeWorkspace.shared.reset(clobberSentinel: clobberSentinel, hasDiskCustomIcon: true)
            let rapidReverseManager = AppIconManager()
            let (enteredF2, releaseF2) = FakeWorkspace.shared.armBlockingGate()
            rapidReverseManager.apply(choice: .liquidGlass, style: .liquidGlass)
            expect(
                enteredF2.wait(timeout: .now() + .seconds(5)) == .success,
                "\\(edition): F2 in-flight setIcon(nil) must start before switching back to .texture"
            )
            expect(
                FakeWorkspace.shared.hasCustomBundleIcon(at: FakeBundle.path),
                "\\(edition): F2 disk must still report Icon\\\\r present while setIcon(nil) is blocked"
            )
            expect(
                FakeDefaults.standard.string(forKey: "appIcon_writtenBundleSignature") == expectedTextureSignature,
                "\\(edition): F2 signature must still equal .texture while setIcon(nil) is blocked"
            )
            rapidReverseManager.apply(choice: .texture, style: .liquidGlass)
            expect(
                rapidReverseManager.pendingBundleWrite != nil,
                "\\(edition): F2 switching back to .texture while setIcon(nil) is in flight must queue a .texture write"
            )
            releaseF2.signal()
            await rapidReverseManager.pendingBundleWrite?.value
            let f2Calls = FakeWorkspace.shared.recordedCalls()
            expect(f2Calls.count == 2, "\\(edition): F2 expected 2 chained setIcon calls (nil then texture), got \\(f2Calls.count)")
            expect(f2Calls[0].imageData == nil, "\\(edition): F2 first call must be the in-flight setIcon(nil)")
            guard let f2TextureData = f2Calls[1].imageData, !f2TextureData.isEmpty, let f2Image = NSImage(data: f2TextureData) else {
                expect(false, "\\(edition): F2 second call must write non-empty .texture image data")
                return
            }
            expect(
                rgbaBytes(of: f2Image) == textureBytes,
                "\\(edition): F2 chained setIcon payload must match rendered .texture icon"
            )
            expect(
                FakeWorkspace.shared.hasCustomBundleIcon(at: FakeBundle.path),
                "\\(edition): F2 final disk state must retain .texture custom Icon\\\\r"
            )
            expect(
                FakeDefaults.standard.string(forKey: "appIcon_writtenBundleSignature") == expectedTextureSignature,
                "\\(edition): F2 final signature must be .texture '|v2'"
            )
            guard let f2Dock = StubApp.shared.applicationIconImage else {
                expect(false, "\\(edition): F2 Dock icon missing after rapid switch back to .texture")
                return
            }
            expect(
                rgbaBytes(of: f2Dock) == textureBytes,
                "\\(edition): F2 final Dock icon must match rendered .texture"
            )
            expect(
                rapidReverseManager.pendingBundleWrite == nil,
                "\\(edition): F2 pendingBundleWrite must clear once the latest write completes"
            )

            renderedByEdition[edition] = EditionRenderedSet(
                liquidGlass: glassBytes,
                texture: textureBytes,
                create: createBytes
            )
        }

        // 4. Verify .dev and .preview rendered pixels differ from .release (and from each other) for every style.
        guard let releaseSet = renderedByEdition[.release],
              let devSet = renderedByEdition[.dev],
              let previewSet = renderedByEdition[.preview] else {
            expect(false, "missing rendered sets for all editions")
            return
        }
        expect(devSet.liquidGlass != releaseSet.liquidGlass, ".dev .liquidGlass pixels must differ from .release")
        expect(previewSet.liquidGlass != releaseSet.liquidGlass, ".preview .liquidGlass pixels must differ from .release")
        expect(devSet.liquidGlass != previewSet.liquidGlass, ".dev and .preview .liquidGlass pixels must differ")

        expect(devSet.texture != releaseSet.texture, ".dev .texture pixels must differ from .release")
        expect(previewSet.texture != releaseSet.texture, ".preview .texture pixels must differ from .release")
        expect(devSet.texture != previewSet.texture, ".dev and .preview .texture pixels must differ")

        expect(devSet.create != releaseSet.create, ".dev .create pixels must differ from .release")
        expect(previewSet.create != releaseSet.create, ".preview .create pixels must differ from .release")
        expect(devSet.create != previewSet.create, ".dev and .preview .create pixels must differ")
    }
}
'''


def main() -> None:
    required = (THEME_STYLE, APP_ICON_CHOICE, APP_ICON_MANAGER, APP_DELEGATE, APP_SETTINGS)
    for path in required:
        if not path.is_file():
            fail(f'missing source file: {path.relative_to(ROOT)}')

    asset_paths = validate_icon_assets()
    app_icon_masters = validate_app_icon_sets()

    choice_src = APP_ICON_CHOICE.read_text(encoding='utf-8')
    manager_src = APP_ICON_MANAGER.read_text(encoding='utf-8')
    delegate_src = APP_DELEGATE.read_text(encoding='utf-8')
    settings_src = APP_SETTINGS.read_text(encoding='utf-8')

    require_absent(manager_src, 'resolved != .texture', 'AppIconManager.swift')
    require_absent(manager_src, 'resolved != .liquidGlass', 'AppIconManager.swift')
    require_contains(manager_src, 'NSApp.dockTile.display()', 'AppIconManager.swift')
    require_contains(manager_src, 'resolved == .liquidGlass ? nil : rendered', 'AppIconManager.swift')
    require_absent(manager_src, 'resolved == .texture ? nil : rendered', 'AppIconManager.swift')
    require_contains(manager_src, 'hasCustomBundleIcon(at:', 'AppIconManager.swift')
    require_contains(manager_src, 'NSWorkspace.shared.setIcon(', 'AppIconManager.swift')

    verify_app_delegate_sync_launch(delegate_src)

    require_contains(settings_src, 'static let appIconChoice = "appIconChoice"', 'AppSettings.swift')
    require_contains(
        settings_src,
        'AppIconManager.shared.apply(choice: appIconChoice, style: themeStyle)',
        'AppSettings.swift',
    )
    require_contains(
        settings_src,
        'AppIconManager.shared.applyAfterThemeSwitch(choice: appIconChoice, style: themeStyle)',
        'AppSettings.swift',
    )
    require_contains(
        settings_src,
        'appIconChoice = AppIconChoice(rawValue: defaults.string(forKey: Key.appIconChoice) ?? "") ?? .automatic',
        'AppSettings.swift',
    )

    app_icon_choice_decl = extract_braced_block(
        choice_src,
        'enum AppIconChoice: String, Codable, CaseIterable, Identifiable, Sendable {',
        'AppIconChoice.swift',
        include_header=True,
    )

    manager_decl = extract_braced_block(
        manager_src,
        '@MainActor\n@Observable\nfinal class AppIconManager {',
        'AppIconManager.swift',
        include_header=True,
    )

    installed_path_block = extract_braced_block(
        manager_decl,
        '    private static func installedBundlePath() -> String? {',
        'AppIconManager.swift installedBundlePath',
        include_header=True,
    )
    patched_manager = replace_exact(
        manager_decl,
        installed_path_block,
        '    private static func installedBundlePath() -> String? {\n        FakeBundle.installedBundlePath()\n    }',
        1,
        'AppIconManager.swift installedBundlePath',
    )
    has_custom_icon_block = extract_braced_block(
        patched_manager,
        'private static func hasCustomBundleIcon(at bundlePath: String) -> Bool {',
        'AppIconManager.swift hasCustomBundleIcon',
        include_header=True,
    )
    patched_manager = replace_exact(
        patched_manager,
        has_custom_icon_block,
        'private static func hasCustomBundleIcon(at bundlePath: String) -> Bool {\n        FakeWorkspace.shared.hasCustomBundleIcon(at: bundlePath)\n    }',
        1,
        'AppIconManager.swift hasCustomBundleIcon',
    )
    patched_manager = replace_at_least(
        patched_manager,
        'NSApp.',
        'StubApp.shared.',
        6,
        'AppIconManager.swift NSApp',
    )
    patched_manager = replace_exact(
        patched_manager,
        'NSImage(named: AppIconChoice.assetName(for: resolved))',
        'FakeAssets.image(named: AppIconChoice.assetName(for: resolved))',
        1,
        'AppIconManager.swift NSImage(named:)',
    )
    patched_manager = replace_exact(
        patched_manager,
        'NSWorkspace.shared.setIcon(',
        'FakeWorkspace.shared.setIcon(',
        1,
        'AppIconManager.swift NSWorkspace.shared.setIcon',
    )
    patched_manager = replace_exact(
        patched_manager,
        'UserDefaults.standard',
        'FakeDefaults.standard',
        3,
        'AppIconManager.swift UserDefaults.standard',
    )
    patched_manager = replace_exact(
        patched_manager,
        '    private init() {',
        '    init() {',
        1,
        'AppIconManager.swift init',
    )
    patched_manager = replace_exact(
        patched_manager,
        '    @ObservationIgnored private var pendingBundleWrite: Task<Void, Never>?',
        '    @ObservationIgnored var pendingBundleWrite: Task<Void, Never>?',
        1,
        'AppIconManager.swift pendingBundleWrite',
    )

    for forbidden in (
        'NSApp',
        'NSImage(named:',
        'NSWorkspace',
        'UserDefaults',
        'Bundle.main',
        'FileManager',
        'homeDirectoryForCurrentUser',
        '/Applications',
    ):
        require_absent(patched_manager, forbidden, 'patched AppIconManager')

    harness_src = replace_exact(
        SWIFT_HARNESS_TEMPLATE,
        '__APP_ICON_CHOICE_DECL__',
        app_icon_choice_decl,
        1,
        'SWIFT_HARNESS_TEMPLATE AppIconChoice placeholder',
    )
    harness_src = replace_exact(
        harness_src,
        '__APP_ICON_MANAGER_DECL__',
        patched_manager,
        1,
        'SWIFT_HARNESS_TEMPLATE AppIconManager placeholder',
    )

    sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=30).strip()
    if not sdk:
        fail('xcrun returned an empty macosx SDK path')

    with tempfile.TemporaryDirectory(prefix='tivano-app-icon-choice-') as temp:
        temp_dir = Path(temp)
        harness_path = temp_dir / 'checks.swift'
        binary_path = temp_dir / 'app-icon-choice-checks'
        harness_path.write_text(harness_src, encoding='utf-8')

        compile_cmd = [
            'xcrun', 'swiftc', '-O', '-parse-as-library', '-swift-version', '6', '-sdk', sdk,
            str(THEME_STYLE),
            str(harness_path),
            '-o', str(binary_path),
        ]
        compiled = subprocess.run(compile_cmd, capture_output=True, text=True, timeout=90)
        if compiled.returncode != 0:
            fail(f'swiftc failed:\n{compiled.stdout}\n{compiled.stderr}')

        executed = subprocess.run(
            [
                str(binary_path),
                str(asset_paths['AppIconChoiceLiquidGlass']),
                str(asset_paths['AppIconChoiceTexture']),
                str(asset_paths['AppIconChoiceCreation']),
                str(app_icon_masters['AppIcon']),
                str(app_icon_masters['AppIconDev']),
                str(app_icon_masters['AppIconPreview']),
            ],
            capture_output=True,
            text=True,
            timeout=30,
        )
        if executed.returncode != 0:
            fail(f'check binary failed:\n{executed.stdout}\n{executed.stderr}')

    print('PASS: app_icon_choice_checks')


if __name__ == '__main__':
    main()
