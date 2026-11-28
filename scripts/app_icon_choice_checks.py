#!/usr/bin/env python3
"""Offline check for AppIconChoice assets, Dock icon switching (including .texture), and bundle icon writes."""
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
APP_SETTINGS = ROOT / 'Tivano/App/AppSettings.swift'
ASSETS_ROOT = ROOT / 'Tivano/Resources/Assets.xcassets'

ICON_ASSETS = (
    ('AppIconChoiceLiquidGlass', 'AppIconChoiceLiquidGlass.imageset'),
    ('AppIconChoiceTexture', 'AppIconChoiceTexture.imageset'),
    ('AppIconChoiceCreation', 'AppIconChoiceCreation.imageset'),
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
        header = png_path.read_bytes()[:24]
        if len(header) < 24 or header[:8] != b'\x89PNG\r\n\x1a\n' or header[12:16] != b'IHDR':
            fail(f'invalid PNG header in {png_path.relative_to(ROOT)}')
        width, height = struct.unpack('>II', header[16:24])
        if width != 1024 or height != 1024:
            fail(f'expected 1024x1024 PNG in {png_path.relative_to(ROOT)}, got {width}x{height}')
        resolved_paths[asset_name] = png_path
    return resolved_paths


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
    private var clobberSentinel: NSImage?

    func reset(clobberSentinel: NSImage) {
        lock.lock()
        calls = []
        nextGate = nil
        self.clobberSentinel = clobberSentinel
        lock.unlock()
    }

    func armGate() -> DispatchSemaphore {
        let sem = DispatchSemaphore(value: 0)
        lock.lock()
        nextGate = sem
        lock.unlock()
        return sem
    }

    func recordedCalls() -> [SetIconCall] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    @discardableResult
    func setIcon(_ image: NSImage?, forFile fullPath: String, options: NSWorkspace.IconCreationOptions = []) -> Bool {
        lock.lock()
        let gate = nextGate
        nextGate = nil
        let sentinel = clobberSentinel
        lock.unlock()

        if let gate {
            _ = gate.wait(timeout: .now() + .seconds(10))
        }

        let data = image?.tiffRepresentation
        lock.lock()
        calls.append(SetIconCall(path: fullPath, imageData: data))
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
        expect(CommandLine.arguments.count == 4, "expected 3 icon PNG paths as arguments")
        let liquidGlassPath = CommandLine.arguments[1]
        let texturePath = CommandLine.arguments[2]
        let creationPath = CommandLine.arguments[3]

        let assetEntries: [(String, String)] = [
            ("AppIconChoiceLiquidGlass", liquidGlassPath),
            ("AppIconChoiceTexture", texturePath),
            ("AppIconChoiceCreation", creationPath),
        ]

        // 1. Verify all 3 PNG assets: 1024x1024, all 4 corners transparent, center (512,512) opaque.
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

        // Sanity-check the StubApp stale Icon\\\\r simulation:
        // setting applicationIconImage = nil while a stale .liquidGlass custom icon exists on disk reads back .liquidGlass.
        fakeAppState.reset(nativeBundleIcon: nativeSentinel, staleDiskCustomIcon: baseLiquidGlassImage)
        StubApp.shared.applicationIconImage = nil
        guard let fallbackRead = StubApp.shared.applicationIconImage else {
            expect(false, "StubApp fallback read must be non-nil")
            return
        }
        expect(rgbaBytes(of: fallbackRead) == baseLiquidGlassBytes, "StubApp nil fallback must reproduce stale .liquidGlass read-back")

        // 3. Verify all 3 editions across .liquidGlass -> .texture -> .create -> .automatic(style: .texture)
        //    plus signature-skip relaunch behavior for .texture.
        var renderedByEdition: [AppEdition: EditionRenderedSet] = [:]

        for edition in [AppEdition.release, .dev, .preview] {
            AppInfo.edition = edition
            FakeDefaults.standard.reset()
            fakeAppState.reset(nativeBundleIcon: nativeSentinel, staleDiskCustomIcon: baseLiquidGlassImage)
            FakeWorkspace.shared.reset(clobberSentinel: clobberSentinel)

            let manager = AppIconManager()

            // Step A: switch to .liquidGlass
            let gateGlass = FakeWorkspace.shared.armGate()
            manager.apply(choice: .liquidGlass, style: .liquidGlass)
            guard let glassDock = StubApp.shared.applicationIconImage else {
                expect(false, "\\(edition): Dock icon missing after .liquidGlass")
                return
            }
            let glassBytes = rgbaBytes(of: glassDock)
            expect(rgbaBytes(of: manager.image) == glassBytes, "\\(edition): manager.image must match Dock icon for .liquidGlass")
            expect(fakeAppState.readSetNilCount() == 0, "\\(edition): .liquidGlass must never set applicationIconImage = nil")
            expect(fakeAppState.readDockDisplayCount() == 1, "\\(edition): .liquidGlass must call dockTile.display()")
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
            guard let glassWriteData = callsAfterGlass[0].imageData, !glassWriteData.isEmpty, NSImage(data: glassWriteData) != nil else {
                expect(false, "\\(edition): .liquidGlass must pass non-empty image data to setIcon")
                return
            }

            // Step B: switch from .liquidGlass to .texture (while stale .liquidGlass Icon\\r is still on disk!)
            let gateTexture = FakeWorkspace.shared.armGate()
            manager.apply(choice: .texture, style: .liquidGlass)
            guard let textureDockImmediate = StubApp.shared.applicationIconImage else {
                expect(false, "\\(edition): Dock icon missing immediately after .texture")
                return
            }
            let textureBytes = rgbaBytes(of: textureDockImmediate)
            expect(rgbaBytes(of: manager.image) == textureBytes, "\\(edition): manager.image must immediately match Dock icon for .texture")
            expect(textureBytes != glassBytes, "\\(edition): .texture must immediately leave .liquidGlass without reading back stale custom icon")
            expect(textureBytes != baseLiquidGlassBytes, "\\(edition): .texture must not equal base .liquidGlass asset")
            expect(textureBytes != nativeSentinelBytes, "\\(edition): .texture must render from AppIconChoiceTexture rather than fallback sentinel")
            expect(fakeAppState.readSetNilCount() == 0, "\\(edition): .texture must never set applicationIconImage = nil")
            expect(fakeAppState.readDockDisplayCount() == 2, "\\(edition): .texture must immediately call dockTile.display()")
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
            expect(callsAfterTexture[1].imageData == nil, "\\(edition): .texture must pass nil to setIcon to clear custom bundle icon")
            guard let textureDockPostClear = StubApp.shared.applicationIconImage else {
                expect(false, "\\(edition): Dock icon missing after setIcon(nil) for .texture")
                return
            }
            let texturePostClearBytes = rgbaBytes(of: textureDockPostClear)
            expect(texturePostClearBytes != clobberSentinelBytes, "\\(edition): post-setIcon(nil) MainActor re-apply must recover from IconServices clobber")
            expect(texturePostClearBytes == textureBytes, "\\(edition): post-setIcon(nil) Dock icon must match rendered .texture icon")
            expect(fakeAppState.readDockDisplayCount() == 3, "\\(edition): post-setIcon(nil) recovery must call dockTile.display()")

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
            expect(createWriteData != glassWriteData, "\\(edition): .create and .liquidGlass setIcon payloads must differ")

            // Step D: switch to .automatic(style: .texture) (exercises renderedCache hit path for .texture!)
            let gateAutoTexture = FakeWorkspace.shared.armGate()
            manager.apply(choice: .automatic, style: .texture)
            guard let autoTextureDockImmediate = StubApp.shared.applicationIconImage else {
                expect(false, "\\(edition): Dock icon missing immediately after .automatic(style: .texture)")
                return
            }
            let autoTextureBytes = rgbaBytes(of: autoTextureDockImmediate)
            expect(autoTextureBytes == textureBytes, "\\(edition): .automatic(style: .texture) must reuse rendered .texture icon")
            expect(rgbaBytes(of: manager.image) == textureBytes, "\\(edition): manager.image must match .texture after .automatic(style: .texture)")
            expect(autoTextureBytes != createBytes && autoTextureBytes != glassBytes, "\\(edition): .automatic(style: .texture) must not retain .create or .liquidGlass")
            expect(fakeAppState.readSetNilCount() == 0, "\\(edition): cached .texture must never set applicationIconImage = nil")
            expect(fakeAppState.readDockDisplayCount() == 5, "\\(edition): cached .texture must immediately call dockTile.display()")
            gateAutoTexture.signal()
            await manager.pendingBundleWrite?.value

            let callsAfterAutoTexture = FakeWorkspace.shared.recordedCalls()
            expect(callsAfterAutoTexture.count == 4, "\\(edition): expected 4 setIcon calls after .automatic(style: .texture), got \\(callsAfterAutoTexture.count)")
            expect(callsAfterAutoTexture[3].path == FakeBundle.path, "\\(edition): setIcon path mismatch after .automatic(style: .texture)")
            expect(callsAfterAutoTexture[3].imageData == nil, "\\(edition): cached .texture must still pass nil to setIcon")
            guard let autoTexturePostClear = StubApp.shared.applicationIconImage else {
                expect(false, "\\(edition): Dock icon missing after cached .texture setIcon(nil)")
                return
            }
            expect(rgbaBytes(of: autoTexturePostClear) == textureBytes, "\\(edition): cached .texture post-setIcon(nil) recovery must restore .texture icon")
            expect(fakeAppState.readDockDisplayCount() == 6, "\\(edition): cached .texture post-setIcon(nil) recovery must call dockTile.display()")

            // Step E: when FakeDefaults already holds the current .texture signature,
            // a fresh AppIconManager applying .texture skips duplicate setIcon while still
            // immediately setting the Dock icon to the rendered texture icon.
            let expectedTextureSignature = "\\(FakeBundle.path)|\\(edition.rawValue)|\\(ThemeStyle.texture.rawValue)|\\(AppInfo.version)|\\(AppInfo.build)"
            expect(
                FakeDefaults.standard.string(forKey: "appIcon_writtenBundleSignature") == expectedTextureSignature,
                "\\(edition): FakeDefaults must record the written .texture bundle signature"
            )
            fakeAppState.reset(nativeBundleIcon: nativeSentinel, staleDiskCustomIcon: baseLiquidGlassImage)
            let freshManager = AppIconManager()
            freshManager.apply(choice: .texture, style: .liquidGlass)
            await freshManager.pendingBundleWrite?.value
            expect(
                freshManager.pendingBundleWrite == nil,
                "\\(edition): matching FakeDefaults signature must skip scheduling duplicate setIcon"
            )
            expect(
                FakeWorkspace.shared.recordedCalls().count == 4,
                "\\(edition): matching FakeDefaults signature must skip duplicate setIcon call"
            )
            guard let relaunchTextureDock = StubApp.shared.applicationIconImage else {
                expect(false, "\\(edition): Dock icon missing after fresh AppIconManager apply(.texture)")
                return
            }
            let relaunchTextureBytes = rgbaBytes(of: relaunchTextureDock)
            expect(
                relaunchTextureBytes == textureBytes,
                "\\(edition): fresh AppIconManager must still apply rendered .texture Dock icon when signature matches"
            )
            expect(
                rgbaBytes(of: freshManager.image) == textureBytes,
                "\\(edition): freshManager.image must match rendered .texture icon"
            )
            expect(
                fakeAppState.readSetNilCount() == 0,
                "\\(edition): signature-skipped .texture must never set applicationIconImage = nil"
            )
            expect(
                fakeAppState.readDockDisplayCount() == 1,
                "\\(edition): signature-skipped .texture must still call dockTile.display()"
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
    required = (THEME_STYLE, APP_ICON_CHOICE, APP_ICON_MANAGER, APP_SETTINGS)
    for path in required:
        if not path.is_file():
            fail(f'missing source file: {path.relative_to(ROOT)}')

    asset_paths = validate_icon_assets()

    choice_src = APP_ICON_CHOICE.read_text(encoding='utf-8')
    manager_src = APP_ICON_MANAGER.read_text(encoding='utf-8')
    settings_src = APP_SETTINGS.read_text(encoding='utf-8')

    require_absent(manager_src, 'resolved != .texture', 'AppIconManager.swift')
    require_contains(manager_src, 'NSApp.dockTile.display()', 'AppIconManager.swift')
    require_contains(manager_src, 'resolved == .texture ? nil : rendered', 'AppIconManager.swift')
    require_contains(manager_src, 'NSWorkspace.shared.setIcon(', 'AppIconManager.swift')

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
        2,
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
