// Creates a Finder alias to /Applications that carries a custom icon.
// A symlink cannot hold one: Finder always draws its target's icon.
//
// Usage: swift applications_alias.swift <icon.png> <output-path>
import AppKit

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("applications_alias: \(message)\n".utf8))
    exit(1)
}

let arguments = CommandLine.arguments
guard arguments.count == 3 else { fail("usage: applications_alias.swift <icon.png> <output-path>") }
let output = URL(fileURLWithPath: arguments[2])

do {
    let bookmark = try URL(fileURLWithPath: "/Applications", isDirectory: true)
        .bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
    try URL.writeBookmarkData(bookmark, to: output)
} catch {
    fail("could not write the alias: \(error.localizedDescription)")
}

guard let icon = NSImage(contentsOfFile: arguments[1]) else { fail("could not read \(arguments[1])") }
guard NSWorkspace.shared.setIcon(icon, forFile: output.path) else { fail("could not set the alias icon") }

// Read it back: a DMG whose alias leads nowhere cannot be installed from.
guard let target = try? URL(resolvingAliasFileAt: output, options: [.withoutUI, .withoutMounting]),
      target.path == "/Applications" else { fail("the alias does not resolve to /Applications") }
