import SwiftUI

extension Chrome {
    /// Foreground ink for added files and `+` markers in diffs, resolved from the theme's success hue.
    static var diffAddition: Color { success }

    /// Foreground ink for deleted files and `−` markers in diffs, resolved from the theme's danger hue.
    static var diffDeletion: Color { danger }

    /// Tinted line background for added diff runs on glass and solid surfaces.
    static var diffAdditionFill: Color { diffAddition.opacity(0.12) }

    /// Tinted line background for deleted diff runs on glass and solid surfaces.
    static var diffDeletionFill: Color { diffDeletion.opacity(0.12) }
}
